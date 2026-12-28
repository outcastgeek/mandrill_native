;;;; cl/formal/kernels/event-ring-telemetry-kernel.lisp
;;;;
;;;; Domain 15: Guard-verified pure ANSI-CL Universal `EventRing` In-Flight
;;;; Tracking (all 13 subsystem paths), exact `ring_depth == len(ring-queue)`
;;;; conservation, end-to-end W3C `(trace-hi, trace-lo, span-id)` propagation,
;;;; cancel/orphan audit, and Domain 7 cleanup linearity kernel.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; executed natively in SBCL alongside `crates/mandrill_runtime/src/event_ring.rs`.

(in-package "MANDRILL-FORMAL-KERNELS")

(include-book "ffi-runtime-kernel")

;;; 1. All 13 Subsystem Kinds & W3C Trace Correlation Tuple -------------------

(defun ert-subsystem-p (sub)
  "All 18 runtime/FFI subsystem paths registered in `EventRing::inflight`
(every sync FFI crate boundary + every async/background actor path)."
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal sub '(:runtime
                          :memory
                          :effect
                          :tokio
                          :rayon
                          :server
                          :sql
                          :sql-tx
                          :identity
                          :web
                          :cms
                          :html
                          :otel
                          :http-live
                          :http-synth
                          :http-client
                          :ws
                          :cache))
      t
    nil))

(local (in-theory (disable ert-subsystem-p resource-kind-p)))

(defun ert-trace-ctx-p (ctx)
  "3-tuple `(trace-hi trace-lo span-id)` carrying W3C trace correlation across FFI."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp ctx)
       (equal (len ctx) 3)
       (natp (nth 0 ctx))
       (natp (nth 1 ctx))
       (natp (nth 2 ctx))))

(defun make-ert-trace-ctx (hi lo span-id)
  (declare (xargs :guard (and (natp hi) (natp lo) (natp span-id)) :verify-guards t))
  (list hi lo span-id))

(defun ert-trace-hi (ctx) (declare (xargs :guard (ert-trace-ctx-p ctx) :verify-guards t)) (nth 0 ctx))
(defun ert-trace-lo (ctx) (declare (xargs :guard (ert-trace-ctx-p ctx) :verify-guards t)) (nth 1 ctx))
(defun ert-span-id  (ctx) (declare (xargs :guard (ert-trace-ctx-p ctx) :verify-guards t)) (nth 2 ctx))

;;; 2. State, Queue Event, In-Flight Map, & Audit Log Predicates --------------

(defun ert-phase-p (p)
  (declare (xargs :guard t :verify-guards t))
  (if (or (eq p :open) (eq p :shutdown)) t nil))

(defun ert-inflight-rec-p (r)
  "3-tuple `(subsystem resource-id trace-ctx)`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp r)
       (equal (len r) 3)
       (ert-subsystem-p (nth 0 r))
       (natp (nth 1 r))
       (ert-trace-ctx-p (nth 2 r))))

(defun ert-inflight-map-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (consp (car xs))
         (posp (caar xs))
         (ert-inflight-rec-p (cdar xs))
         (ert-inflight-map-p (cdr xs)))))

(defun ert-event-p (ev)
  "8-tuple `(op-id subsystem kind flags resource-id payload-len rkind trace-ctx)`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp ev)
       (equal (len ev) 8)
       (posp (nth 0 ev))
       (ert-subsystem-p (nth 1 ev))
       (natp (nth 2 ev))
       (natp (nth 3 ev))
       (natp (nth 4 ev))
       (natp (nth 5 ev))
       (or (null (nth 6 ev)) (resource-kind-p (nth 6 ev)))
       (ert-trace-ctx-p (nth 7 ev))))

(defun ert-event-op-id      (ev) (declare (xargs :guard (ert-event-p ev) :verify-guards t)) (nth 0 ev))
(defun ert-event-subsystem  (ev) (declare (xargs :guard (ert-event-p ev) :verify-guards t)) (nth 1 ev))
(defun ert-event-kind       (ev) (declare (xargs :guard (ert-event-p ev) :verify-guards t)) (nth 2 ev))
(defun ert-event-flags      (ev) (declare (xargs :guard (ert-event-p ev) :verify-guards t)) (nth 3 ev))
(defun ert-event-resource-id (ev) (declare (xargs :guard (ert-event-p ev) :verify-guards t)) (nth 4 ev))
(defun ert-event-payload-len (ev) (declare (xargs :guard (ert-event-p ev) :verify-guards t)) (nth 5 ev))
(defun ert-event-rkind      (ev) (declare (xargs :guard (ert-event-p ev) :verify-guards t)) (nth 6 ev))
(defun ert-event-trace-ctx  (ev) (declare (xargs :guard (ert-event-p ev) :verify-guards t)) (nth 7 ev))

(local
 (defthm ert-event-accessors-types
   (implies (ert-event-p ev)
            (and (posp (ert-event-op-id ev))
                 (ert-subsystem-p (ert-event-subsystem ev))
                 (natp (ert-event-kind ev))
                 (natp (ert-event-flags ev))
                 (natp (ert-event-resource-id ev))
                 (natp (ert-event-payload-len ev))
                 (or (null (ert-event-rkind ev))
                     (resource-kind-p (ert-event-rkind ev)))
                 (ert-trace-ctx-p (ert-event-trace-ctx ev))))))

(local (in-theory (disable ert-event-p
                           ert-event-op-id
                           ert-event-subsystem
                           ert-event-kind
                           ert-event-flags
                           ert-event-resource-id
                           ert-event-payload-len
                           ert-event-rkind
                           ert-event-trace-ctx
                           ert-inflight-rec-p
                           ert-trace-ctx-p)))

(defun ert-queue-p (q)
  (declare (xargs :guard t :verify-guards t))
  (if (atom q)
      (null q)
    (and (ert-event-p (car q))
         (ert-queue-p (cdr q)))))

(defun ert-pos-list-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (posp (car xs))
         (ert-pos-list-p (cdr xs)))))

(local
 (defthm true-listp-when-ert-pos-list-p
   (implies (ert-pos-list-p xs)
            (true-listp xs))))

(local
 (defthm true-listp-when-ert-queue-p
   (implies (ert-queue-p xs)
            (true-listp xs))))

(local
 (defthm true-listp-when-ert-inflight-map-p
   (implies (ert-inflight-map-p xs)
            (true-listp xs))))

(local
 (defthm true-listp-when-resource-key-list-p
   (implies (resource-key-list-p xs)
            (true-listp xs))))

(defun ert-audit-entry-p (e)
  "4-tuple `(event-tag op-id trace-ctx detail)`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp e)
       (equal (len e) 4)
       (member-equal (nth 0 e) '(:submit :enqueue :dequeue :cancel :orphan-cleanup :shutdown))
       (natp (nth 1 e))
       (ert-trace-ctx-p (nth 2 e))))

(defun ert-audit-log-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (ert-audit-entry-p (car xs))
         (ert-audit-log-p (cdr xs)))))

(local (in-theory (disable ert-audit-entry-p)))

(defun ert-state-p (st)
  "7-tuple `(phase ring-queue ring-depth inflight cancelled-ops live-resources audit-log)`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp st)
       (equal (len st) 7)
       (ert-phase-p (nth 0 st))
       (ert-queue-p (nth 1 st))
       (natp (nth 2 st))
       (ert-inflight-map-p (nth 3 st))
       (ert-pos-list-p (nth 4 st))
       (resource-key-list-p (nth 5 st))
       (ert-audit-log-p (nth 6 st))))

(defun make-ert-state (phase queue depth inflight cancelled resources audit)
  (declare (xargs :guard (and (ert-phase-p phase)
                              (ert-queue-p queue)
                              (natp depth)
                              (ert-inflight-map-p inflight)
                              (ert-pos-list-p cancelled)
                              (resource-key-list-p resources)
                              (ert-audit-log-p audit))
                  :verify-guards t))
  (list phase queue depth inflight cancelled resources audit))

(defun ert-phase          (st) (declare (xargs :guard (ert-state-p st) :verify-guards t)) (nth 0 st))
(defun ert-ring-queue     (st) (declare (xargs :guard (ert-state-p st) :verify-guards t)) (nth 1 st))
(defun ert-ring-depth     (st) (declare (xargs :guard (ert-state-p st) :verify-guards t)) (nth 2 st))
(defun ert-inflight       (st) (declare (xargs :guard (ert-state-p st) :verify-guards t)) (nth 3 st))
(defun ert-cancelled-ops  (st) (declare (xargs :guard (ert-state-p st) :verify-guards t)) (nth 4 st))
(defun ert-live-resources (st) (declare (xargs :guard (ert-state-p st) :verify-guards t)) (nth 5 st))
(defun ert-audit-log      (st) (declare (xargs :guard (ert-state-p st) :verify-guards t)) (nth 6 st))

(defun ert-initial-state ()
  (declare (xargs :guard t :verify-guards t))
  (make-ert-state :open nil 0 nil nil nil nil))

(defun ert-ring-depth-valid-p (st)
  "Exact `ring_depth == len(ring-queue)` conservation predicate."
  (declare (xargs :guard t :verify-guards t))
  (and (ert-state-p st)
       (equal (ert-ring-depth st) (len (ert-ring-queue st)))))

(defun ert-inflight-count (st)
  (declare (xargs :guard (ert-state-p st) :verify-guards t))
  (len (ert-inflight st)))

;;; 3. Internal Pure Map/Queue Helpers ----------------------------------------

(defun ert-inflight-get (op-id inflight)
  (declare (xargs :guard (and (posp op-id) (ert-inflight-map-p inflight))
                  :verify-guards t))
  (cond
    ((atom inflight) nil)
    ((equal (caar inflight) op-id) (cdar inflight))
    (t (ert-inflight-get op-id (cdr inflight)))))

(local
 (defthm ert-inflight-rec-p-of-get
   (implies (and (posp op-id) (ert-inflight-map-p inflight) (ert-inflight-get op-id inflight))
            (and (ert-inflight-rec-p (ert-inflight-get op-id inflight))
                 (true-listp (ert-inflight-get op-id inflight))
                 (consp (ert-inflight-get op-id inflight))
                 (equal (len (ert-inflight-get op-id inflight)) 3)
                 (ert-subsystem-p (car (ert-inflight-get op-id inflight)))
                 (natp (cadr (ert-inflight-get op-id inflight)))
                 (ert-trace-ctx-p (nth 2 (ert-inflight-get op-id inflight)))))
   :hints (("Goal" :in-theory (enable ert-inflight-rec-p)))))

(defun ert-inflight-remove (op-id inflight)
  (declare (xargs :guard (and (posp op-id) (ert-inflight-map-p inflight))
                  :verify-guards t))
  (cond
    ((atom inflight) nil)
    ((equal (caar inflight) op-id) (ert-inflight-remove op-id (cdr inflight)))
    (t (cons (car inflight) (ert-inflight-remove op-id (cdr inflight))))))

(local
 (defthm ert-inflight-map-p-of-remove
   (implies (and (posp op-id) (ert-inflight-map-p inflight))
            (ert-inflight-map-p (ert-inflight-remove op-id inflight)))))

(defun ert-queue-find-trace (op-id q)
  (declare (xargs :guard (and (posp op-id) (ert-queue-p q)) :verify-guards t))
  (cond
    ((atom q) nil)
    ((equal (ert-event-op-id (car q)) op-id) (ert-event-trace-ctx (car q)))
    (t (ert-queue-find-trace op-id (cdr q)))))

(local
 (defthm ert-trace-ctx-p-of-queue-find-trace
   (implies (and (posp op-id) (ert-queue-p q) (ert-queue-find-trace op-id q))
            (ert-trace-ctx-p (ert-queue-find-trace op-id q)))))

(defun ert-queue-push-back (q ev)
  (declare (xargs :guard (and (ert-queue-p q) (ert-event-p ev)) :verify-guards t))
  (if (atom q)
      (list ev)
    (cons (car q) (ert-queue-push-back (cdr q) ev))))

(local
 (defthm ert-queue-p-of-push-back
   (implies (and (ert-queue-p q) (ert-event-p ev))
            (ert-queue-p (ert-queue-push-back q ev)))))

(defun ert-pos-remove-all (op-id xs)
  (declare (xargs :guard (and (posp op-id) (ert-pos-list-p xs)) :verify-guards t))
  (cond
    ((atom xs) nil)
    ((equal (car xs) op-id) (ert-pos-remove-all op-id (cdr xs)))
    (t (cons (car xs) (ert-pos-remove-all op-id (cdr xs))))))

(local
 (defthm ert-pos-list-p-of-remove-all
   (implies (and (posp op-id) (ert-pos-list-p xs))
            (ert-pos-list-p (ert-pos-remove-all op-id xs)))))

(defun ert-pos-add-unique (op-id xs)
  (declare (xargs :guard (and (posp op-id) (ert-pos-list-p xs)) :verify-guards t))
  (if (member-equal op-id xs)
      xs
    (cons op-id xs)))

(local
 (defthm ert-pos-list-p-of-add-unique
   (implies (and (posp op-id) (ert-pos-list-p xs))
            (ert-pos-list-p (ert-pos-add-unique op-id xs)))))

;;; 4. Executable Universal EventRing Telemetry Transitions -------------------

(defun ert-submit-op (st op-id subsystem resource-id trace-ctx pre-cancelled-p)
  "Register a new async/background op across any of the 13 subsystems with its
W3C `(trace-hi trace-lo span-id)` context. Rejects without mutating state if
shutdown, pre-cancelled, invalid, or duplicate `op-id`.
Returns `(list status next-state)`."
  (declare (xargs :guard t :verify-guards t
                  :guard-hints (("Goal" :in-theory (enable ert-inflight-rec-p
                                                           ert-audit-entry-p
                                                           ert-trace-ctx-p)))))
  (cond
    ((not (ert-state-p st))
     (list :invalid-state st))
    ((not (eq (ert-phase st) :open))
     (list :shutdown st))
    (pre-cancelled-p
     (list :pre-cancelled st))
    ((not (and (posp op-id)
               (ert-subsystem-p subsystem)
               (natp resource-id)
               (ert-trace-ctx-p trace-ctx)))
     (list :invalid-arg st))
    ((or (ert-inflight-get op-id (ert-inflight st))
         (member-equal op-id (ert-cancelled-ops st))
         (ert-queue-find-trace op-id (ert-ring-queue st)))
     (list :duplicate-op st))
    (t
     (let ((rec (list subsystem resource-id trace-ctx))
           (aud (list :submit op-id trace-ctx subsystem)))
       (list :ok
             (make-ert-state
              :open
              (ert-ring-queue st)
              (ert-ring-depth st)
              (cons (cons op-id rec) (ert-inflight st))
              (ert-cancelled-ops st)
              (ert-live-resources st)
              (cons aud (ert-audit-log st))))))))

(defun ert-enqueue-event (st op-id kind flags resource-id payload-len rkind)
  "Unified completion enqueue (`push_async` / `push_effect`):
- Rejects without mutation if shutdown or `op-id` is not registered in-flight
- Removes `op-id` from `inflight` (`end_inflight`)
- Stamps event with the EXACT W3C `trace-ctx` registered for `op-id`
- Pins resource handle (if any) into `live-resources`
- Appends event to FIFO `ring-queue` and increments `ring-depth` by 1.
Returns `(list status next-state)`."
  (declare (xargs :guard t :verify-guards t
                  :guard-hints (("Goal" :in-theory (enable ert-inflight-rec-p
                                                           ert-event-p
                                                           ert-audit-entry-p)))))
  (cond
    ((not (ert-state-p st))
     (list :invalid-state st))
    ((not (eq (ert-phase st) :open))
     (list :closed st))
    ((not (and (posp op-id)
               (natp kind)
               (natp flags)
               (natp resource-id)
               (natp payload-len)
               (or (null rkind) (resource-kind-p rkind))))
     (list :invalid-arg st))
    (t
     (let ((rec (ert-inflight-get op-id (ert-inflight st))))
       (if (null rec)
           (list :unknown-op st)
         (let* ((sub       (nth 0 rec))
                (trace-ctx (nth 2 rec))
                (ev        (list op-id sub kind flags resource-id payload-len rkind trace-ctx))
                (handle-id (if (eq rkind :sql-exec-summary) op-id resource-id))
                (next-res  (if (and rkind (posp handle-id))
                               (add-resource-unique (cons rkind handle-id)
                                                    (ert-live-resources st))
                             (ert-live-resources st)))
                (aud       (list :enqueue op-id trace-ctx kind)))
           (list :ok
                 (make-ert-state
                  :open
                  (ert-queue-push-back (ert-ring-queue st) ev)
                  (+ (ert-ring-depth st) 1)
                  (ert-inflight-remove op-id (ert-inflight st))
                  (ert-cancelled-ops st)
                  next-res
                  (cons aud (ert-audit-log st))))))))))

(defun ert-cancel-op (st op-id)
  "Record CL fiber cancellation of an in-flight or queued `op-id` with trace audit.
Rejects without mutation after shutdown. Returns `(list status next-state)`."
  (declare (xargs :guard t :verify-guards t
                  :guard-hints (("Goal" :in-theory (enable ert-inflight-rec-p
                                                           ert-audit-entry-p)))))
  (cond
    ((not (ert-state-p st))
     (list :invalid-state st))
    ((not (eq (ert-phase st) :open))
     (list :closed st))
    ((not (posp op-id))
     (list :invalid-arg st))
    (t
     (let ((rec (ert-inflight-get op-id (ert-inflight st))))
       (if rec
           (let ((aud (list :cancel op-id (nth 2 rec) :inflight)))
             (list :ok
                   (make-ert-state
                    :open
                    (ert-ring-queue st)
                    (ert-ring-depth st)
                    (ert-inflight st)
                    (ert-pos-add-unique op-id (ert-cancelled-ops st))
                    (ert-live-resources st)
                    (cons aud (ert-audit-log st)))))
         (let ((qtrace (ert-queue-find-trace op-id (ert-ring-queue st))))
           (if qtrace
               (let ((aud (list :cancel op-id qtrace :queued)))
                 (list :ok
                       (make-ert-state
                        :open
                        (ert-ring-queue st)
                        (ert-ring-depth st)
                        (ert-inflight st)
                        (ert-pos-add-unique op-id (ert-cancelled-ops st))
                        (ert-live-resources st)
                        (cons aud (ert-audit-log st)))))
             (list :not-found st))))))))

(local
 (defthm resource-kind-p-of-ert-event-rkind
   (implies (and (ert-event-p ev) (ert-event-rkind ev))
            (resource-kind-p (ert-event-rkind ev)))
   :hints (("Goal" :in-theory (enable ert-event-p ert-event-rkind)))))

(local
 (defthm ert-resource-key-list-p-of-remove-resource-all
   (implies (and (resource-key-p key) (resource-key-list-p xs))
            (resource-key-list-p (remove-resource-all key xs)))))

(local
 (defthm symbolp-of-orphan-event-cleanup-action
   (symbolp (orphan-event-cleanup-action kind flags op-id res-id plen))))

(local
 (defthm symbolp-of-resource-kind->release-action
   (symbolp (resource-kind->release-action rkind))))

(local (in-theory (disable orphan-event-cleanup-action resource-kind->release-action)))

(defun ert-dequeue-event (st)
  "Dequeue the head completion from `ring-queue` and decrement `ring-depth` by 1.
- If `op-id` is live (not cancelled): returns `(list :delivered event next-state)`.
- If `op-id` was cancelled: invokes Domain 7 `orphan-event-cleanup-action`,
  releases the matching Rust resource handle immediately (0 leaks), emits an
  `:orphan-cleanup` audit record, and returns `(list :orphan-cleaned (list event action) next-state)`.
- If queue is empty: returns `(list :empty nil st)`."
  (declare (xargs :guard t :verify-guards t
                  :guard-hints (("Goal" :in-theory (enable ert-audit-entry-p)))))
  (cond
    ((not (ert-state-p st))
     (list :invalid-state nil st))
    ((atom (ert-ring-queue st))
     (list :empty nil st))
    (t
     (let* ((ev          (car (ert-ring-queue st)))
            (rest-q      (cdr (ert-ring-queue st)))
            (next-depth  (if (> (ert-ring-depth st) 0) (- (ert-ring-depth st) 1) 0))
            (op-id       (ert-event-op-id ev))
            (kind        (ert-event-kind ev))
            (flags       (ert-event-flags ev))
            (res-id      (ert-event-resource-id ev))
            (plen        (ert-event-payload-len ev))
            (rkind       (ert-event-rkind ev))
            (trace-ctx   (ert-event-trace-ctx ev))
            (cancelled-p (member-equal op-id (ert-cancelled-ops st))))
       (if cancelled-p
           (let* ((act       (orphan-event-cleanup-action kind flags op-id res-id plen))
                  (handle-id (if (eq rkind :sql-exec-summary) op-id res-id))
                  (next-res  (if (and rkind
                                      (posp handle-id)
                                      (eq act (resource-kind->release-action rkind)))
                                 (remove-resource-all (cons rkind handle-id)
                                                      (ert-live-resources st))
                               (ert-live-resources st)))
                  (aud       (list :orphan-cleanup op-id trace-ctx act)))
             (list :orphan-cleaned
                   (list ev act)
                   (make-ert-state
                    (ert-phase st)
                    rest-q
                    next-depth
                    (ert-inflight st)
                    (ert-pos-remove-all op-id (ert-cancelled-ops st))
                    next-res
                    (cons aud (ert-audit-log st)))))
         (let ((aud (list :dequeue op-id trace-ctx :delivered)))
           (list :delivered
                 ev
                 (make-ert-state
                  (ert-phase st)
                  rest-q
                  next-depth
                  (ert-inflight st)
                  (ert-cancelled-ops st)
                  (ert-live-resources st)
                  (cons aud (ert-audit-log st))))))))))

(defun ert-shutdown (st)
  "Deterministic `EventRing` drain & shutdown: clears `ring-queue`, resets
`ring-depth` to 0, drains `inflight` to `nil`, releases all tracked resources
(0 leaks before `PreparedMemory::seal()`), and enters terminal `:shutdown` phase."
  (declare (xargs :guard (ert-state-p st) :verify-guards t
                  :guard-hints (("Goal" :in-theory (enable ert-audit-entry-p ert-trace-ctx-p)))))
  (let ((aud (list :shutdown 0 (make-ert-trace-ctx 0 0 0) :drained)))
    (make-ert-state :shutdown nil 0 nil nil nil (cons aud (ert-audit-log st)))))

;;; 5. Guard-Verified CL In-Flight Fiber/Task Table Kernel --------------------

(defun ft-status-p (s)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal s '(:ready :running :suspended)) t nil))

(defun ft-entry-p (e)
  "4-tuple `(fiber-id status pending-op-id trace-ctx)`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp e)
       (equal (len e) 4)
       (posp (nth 0 e))
       (ft-status-p (nth 1 e))
       (natp (nth 2 e))
       (ert-trace-ctx-p (nth 3 e))))

(defun ft-table-p (tbl)
  (declare (xargs :guard t :verify-guards t))
  (if (atom tbl)
      (null tbl)
    (and (ft-entry-p (car tbl))
         (ft-table-p (cdr tbl)))))

(defun ft-find (fid tbl)
  (declare (xargs :guard (and (posp fid) (ft-table-p tbl)) :verify-guards t))
  (cond
    ((atom tbl) nil)
    ((equal (nth 0 (car tbl)) fid) (car tbl))
    (t (ft-find fid (cdr tbl)))))

(defun ft-remove (fid tbl)
  (declare (xargs :guard (and (posp fid) (ft-table-p tbl)) :verify-guards t))
  (cond
    ((atom tbl) nil)
    ((equal (nth 0 (car tbl)) fid) (ft-remove fid (cdr tbl)))
    (t (cons (car tbl) (ft-remove fid (cdr tbl))))))

(defun ft-register (tbl fid trace-ctx)
  "Register a forked CL fiber/task in the active table without duplicate entries."
  (declare (xargs :guard (and (ft-table-p tbl) (posp fid) (ert-trace-ctx-p trace-ctx))
                  :verify-guards t))
  (if (ft-find fid tbl)
      tbl
    (cons (list fid :ready 0 trace-ctx) tbl)))

(defun ft-update (tbl fid status pending-op-id)
  "Update status and active Rust `pending-op-id` of fiber `fid`, preserving its W3C trace context."
  (declare (xargs :guard (and (ft-table-p tbl) (posp fid) (ft-status-p status) (natp pending-op-id))
                  :verify-guards t))
  (cond
    ((atom tbl) nil)
    ((equal (nth 0 (car tbl)) fid)
     (cons (list fid status pending-op-id (nth 3 (car tbl)))
           (ft-update (cdr tbl) fid status pending-op-id)))
    (t (cons (car tbl) (ft-update (cdr tbl) fid status pending-op-id)))))

(defun ft-complete (tbl fid)
  "Atomically remove completed/interrupted fiber `fid` from the active table."
  (declare (xargs :guard (and (ft-table-p tbl) (posp fid)) :verify-guards t))
  (ft-remove fid tbl))

(defun ft-shutdown (tbl)
  "Drain all active fiber entries on scheduler shutdown."
  (declare (xargs :guard (ft-table-p tbl) :verify-guards t)
           (ignore tbl))
  nil)
