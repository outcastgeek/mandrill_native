;;;; cl/formal/models/cancellation-bridge-proofs.lisp
;;;;
;;;; Domain 16 Inductive Proof Model 2:
;;;; Bidirectional Rust <-> CL Cancellation Bridge across:
;;;; - `EventRing` completion events
;;;; - `op_cancellations` (`PreparedCancellationPool` slot lifecycle)
;;;; - `PreparedTokioSleep` timer frames, `TokioBlocking`, and `RayonCpu` drivers
;;;; - `RegionalByteStore` pinned payload handles
;;;; - Bidirectional Rust <-> CL linked cancellation token symmetry
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

;;; ===========================================================================
;;; Part 1: Cross-FFI Cancellation Bridge State Machine (`cb-state`)
;;; ===========================================================================

(defun cb-op-kind-p (k)
  (if (member-equal k '(:tokio-sleep :tokio-blocking :rayon-cpu)) t nil))

(defun cb-op-phase-p (p)
  (if (member-equal p '(:active :completed :cancelled)) t nil))

(defun cb-op-rec-p (r)
  (and (true-listp r)
       (equal (len r) 2)
       (cb-op-kind-p (nth 0 r))
       (cb-op-phase-p (nth 1 r))))

(defun cb-op-entry-p (e)
  (and (consp e)
       (posp (car e))
       (cb-op-rec-p (cdr e))))

(defun cb-op-map-p (m)
  (if (atom m)
      (null m)
    (and (cb-op-entry-p (car m))
         (cb-op-map-p (cdr m)))))

(defun cb-pos-list-p (xs)
  (if (atom xs)
      (null xs)
    (and (posp (car xs))
         (cb-pos-list-p (cdr xs)))))

(defun cb-payload-entry-p (e)
  "Pinned `RegionalByteStore` handle `(op-id . handle-id)`."
  (and (consp e)
       (posp (car e))
       (posp (cdr e))))

(defun cb-payload-map-p (xs)
  (if (atom xs)
      (null xs)
    (and (cb-payload-entry-p (car xs))
         (cb-payload-map-p (cdr xs)))))

(defun cb-ring-event-p (ev)
  (and (true-listp ev)
       (equal (len ev) 2)
       (posp (nth 0 ev))
       (member-equal (nth 1 ev) '(:ok :cancelled))))

(defun cb-ring-list-p (xs)
  (if (atom xs)
      (null xs)
    (and (cb-ring-event-p (car xs))
         (cb-ring-list-p (cdr xs)))))

(defun cb-state-p (st)
  "5-tuple `(list ops ring-events cancel-slots timer-frames payload-handles)`."
  (and (true-listp st)
       (equal (len st) 5)
       (cb-op-map-p (nth 0 st))
       (cb-ring-list-p (nth 1 st))
       (cb-pos-list-p (nth 2 st))
       (cb-pos-list-p (nth 3 st))
       (cb-payload-map-p (nth 4 st))))

(defun make-cb-state (ops ring cancel-slots timer-frames payload-handles)
  (list ops ring cancel-slots timer-frames payload-handles))

(defun cb-ops             (st) (nth 0 st))
(defun cb-ring            (st) (nth 1 st))
(defun cb-cancel-slots    (st) (nth 2 st))
(defun cb-timer-frames    (st) (nth 3 st))
(defun cb-payload-handles (st) (nth 4 st))

;;; Map and pool primitives

(defun cb-op-get (op-id ops)
  (cond
    ((atom ops) nil)
    ((equal (caar ops) op-id) (cdar ops))
    (t (cb-op-get op-id (cdr ops)))))

(defun cb-op-set (op-id rec ops)
  (cond
    ((atom ops) (list (cons op-id rec)))
    ((equal (caar ops) op-id) (cons (cons op-id rec) (cdr ops)))
    (t (cons (car ops) (cb-op-set op-id rec (cdr ops))))))

(defun cb-id-add-unique (id xs)
  (if (member-equal id xs) xs (cons id xs)))

(defun cb-id-remove-all (id xs)
  (cond
    ((atom xs) nil)
    ((equal (car xs) id) (cb-id-remove-all id (cdr xs)))
    (t (cons (car xs) (cb-id-remove-all id (cdr xs))))))

(defun cb-payload-has-op-p (op-id pm)
  (cond
    ((atom pm) nil)
    ((equal (caar pm) op-id) t)
    (t (cb-payload-has-op-p op-id (cdr pm)))))

(defun cb-payload-get (op-id pm)
  (cond
    ((atom pm) nil)
    ((equal (caar pm) op-id) (cdar pm))
    (t (cb-payload-get op-id (cdr pm)))))

(defun cb-payload-put (op-id handle-id pm)
  (cond
    ((atom pm) (list (cons op-id handle-id)))
    ((equal (caar pm) op-id) (cons (cons op-id handle-id) (cdr pm)))
    (t (cons (car pm) (cb-payload-put op-id handle-id (cdr pm))))))

(defun cb-payload-remove-all (op-id pm)
  (cond
    ((atom pm) nil)
    ((equal (caar pm) op-id) (cb-payload-remove-all op-id (cdr pm)))
    (t (cons (car pm) (cb-payload-remove-all op-id (cdr pm))))))

;;; Bridge transitions

(defun cb-cl-submit (st op-id kind cl-token-cancelled-p payload-id)
  "CL fiber pre-submit cancellation gate + Rust FFI submission.
- If `cl-token-cancelled-p` is T, submits 0 ops and allocates 0 cancel/timer/payload slots.
- Otherwise registers `op-id` as `:active`, acquires 1 `PreparedCancellationPool` slot,
  acquires 1 `PreparedTokioSleep` timer frame if `kind == :tokio-sleep`, and pins
  `payload-id` in `RegionalByteStore` if `payload-id > 0`."
  (cond
    (cl-token-cancelled-p
     (cons st :pre-cancelled))
    ((or (not (posp op-id))
         (not (cb-op-kind-p kind))
         (not (natp payload-id)))
     (cons st :invalid-arg))
    ((cb-op-get op-id (cb-ops st))
     (cons st :duplicate-op))
    (t
     (let* ((ops1   (cb-op-set op-id (list kind :active) (cb-ops st)))
            (csl1   (cb-id-add-unique op-id (cb-cancel-slots st)))
            (tfr1   (if (eq kind :tokio-sleep)
                        (cb-id-add-unique op-id (cb-timer-frames st))
                      (cb-timer-frames st)))
            (pay1   (if (posp payload-id)
                        (cb-payload-put op-id payload-id (cb-payload-handles st))
                      (cb-payload-handles st))))
       (cons (make-cb-state ops1 (cb-ring st) csl1 tfr1 pay1)
             :submitted)))))

(defun cb-op-cancel (st op-id)
  "Mid-flight `mandrill_runtime_op_cancel(op_id)`:
- Absent -> `:not-found` (no-op).
- Already `:cancelled` -> `:already-cancelled` (idempotent no-op).
- Already `:completed` -> `:already-completed` (idempotent no-op).
- Active -> transitions `op-id` to `:cancelled`, interrupts active driver,
  releases its `PreparedCancellationPool` slot, releases its `PreparedTokioSleep`
  timer frame, releases any pinned `RegionalByteStore` handle, and pushes
  `(op-id :cancelled)` onto `EventRing`."
  (let ((rec (cb-op-get op-id (cb-ops st))))
    (cond
      ((null rec)
       (cons st :not-found))
      ((eq (nth 1 rec) :cancelled)
       (cons st :already-cancelled))
      ((eq (nth 1 rec) :completed)
       (cons st :already-completed))
      (t
       (let* ((kind (nth 0 rec))
              (ops1 (cb-op-set op-id (list kind :cancelled) (cb-ops st)))
              (ring1 (cons (list op-id :cancelled) (cb-ring st)))
              (csl1 (cb-id-remove-all op-id (cb-cancel-slots st)))
              (tfr1 (cb-id-remove-all op-id (cb-timer-frames st)))
              (pay1 (cb-payload-remove-all op-id (cb-payload-handles st))))
         (cons (make-cb-state ops1 ring1 csl1 tfr1 pay1)
               :cancelled))))))

(defun cb-complete-op (st op-id)
  "Normal completion of an active op: transitions to `:completed`, releases its
cancellation slot, timer frame, and payload handle, and enqueues `(op-id :ok)`."
  (let ((rec (cb-op-get op-id (cb-ops st))))
    (if (and rec (eq (nth 1 rec) :active))
        (let* ((kind (nth 0 rec))
               (ops1 (cb-op-set op-id (list kind :completed) (cb-ops st)))
               (ring1 (cons (list op-id :ok) (cb-ring st)))
               (csl1 (cb-id-remove-all op-id (cb-cancel-slots st)))
               (tfr1 (cb-id-remove-all op-id (cb-timer-frames st)))
               (pay1 (cb-payload-remove-all op-id (cb-payload-handles st))))
          (cons (make-cb-state ops1 ring1 csl1 tfr1 pay1)
                :completed))
      (cons st :ignored))))

(defun cb-submit-race-with-concurrent-cancel (st op-id kind payload-id)
  "Model of the submit-vs-cancel race window:
1. Pre-submit check sees CL token uncancelled (`nil`), so FFI submit runs.
2. CL fiber cancels concurrently while FFI submit is in-flight.
3. CL runs its mandatory post-submit cancel check and invokes `cb-op-cancel`."
  (let ((sub (cb-cl-submit st op-id kind nil payload-id)))
    (if (not (eq (cdr sub) :submitted))
        sub
      (cb-op-cancel (car sub) op-id))))

;;; Local inductive lemmas for Part 1

(local
 (defthm cb-op-get-of-set-same
   (equal (cb-op-get k (cb-op-set k v ops)) v)))

(local
 (defthm cb-op-get-of-set-other
   (implies (not (equal k1 k2))
            (equal (cb-op-get k1 (cb-op-set k2 v ops))
                   (cb-op-get k1 ops)))))

(local
 (defthm cb-member-of-id-remove-all
   (iff (member-equal x (cb-id-remove-all k xs))
        (and (not (equal x k))
             (member-equal x xs)))))

(local
 (defthm cb-id-remove-all-when-absent
   (implies (and (true-listp xs)
                 (not (member-equal k xs)))
            (equal (cb-id-remove-all k xs) xs))))

(local
 (defthm cb-id-remove-all-of-add-unique-when-absent
   (implies (and (true-listp xs)
                 (not (member-equal k xs)))
            (equal (cb-id-remove-all k (cb-id-add-unique k xs)) xs))))

(local
 (defthm cb-payload-has-op-of-remove-all
   (iff (cb-payload-has-op-p x (cb-payload-remove-all k pm))
        (and (not (equal x k))
             (cb-payload-has-op-p x pm)))))

(local
 (defthm cb-payload-get-of-remove-all-other
   (implies (not (equal x k))
            (equal (cb-payload-get x (cb-payload-remove-all k pm))
                   (cb-payload-get x pm)))))

(local
 (defthm cb-payload-remove-all-when-absent
   (implies (and (true-listp pm)
                 (not (cb-payload-has-op-p k pm)))
            (equal (cb-payload-remove-all k pm) pm))))

(local
 (defthm cb-payload-remove-all-of-put-when-absent
   (implies (and (true-listp pm)
                 (not (cb-payload-has-op-p k pm)))
            (equal (cb-payload-remove-all k (cb-payload-put k h pm)) pm))))

(local
 (defthm cb-true-listp-of-pos-list
   (implies (cb-pos-list-p xs)
            (true-listp xs))))

(local
 (defthm cb-true-listp-of-payload-map
   (implies (cb-payload-map-p pm)
            (true-listp pm))))

;;; ===========================================================================
;;; Mandatory Cancellation Bridge Theorems 1–4
;;; ===========================================================================

;; Theorem 1: Pre-cancelled CL fiber submits 0 Rust ops and allocates 0
;; cancellation slots, 0 timer frames, and 0 `RegionalByteStore` payload handles.
(defthm pre-cancelled-cl-fiber-submits-zero-ops-and-allocates-zero-slots
  (implies (cb-state-p st)
           (let ((res (cb-cl-submit st op-id kind t payload-id)))
             (and (equal (cdr res) :pre-cancelled)
                  (equal (car res) st)
                  (equal (cb-ops (car res)) (cb-ops st))
                  (equal (cb-cancel-slots (car res)) (cb-cancel-slots st))
                  (equal (cb-timer-frames (car res)) (cb-timer-frames st))
                  (equal (cb-payload-handles (car res)) (cb-payload-handles st))))))

;; Theorem 2: Mid-flight `op-cancel` on ANY active op (`:tokio-sleep`,
;; `:tokio-blocking`, or `:rayon-cpu`) transitions it to `:cancelled` and
;; releases its cancellation slot, its timer frame, AND any pinned payload handle (0 leaks!).
(defthm mid-flight-op-cancel-releases-all-slots-zero-leaks
  (implies (and (cb-state-p st)
                (posp op-id)
                (cb-op-get op-id (cb-ops st))
                (eq (nth 1 (cb-op-get op-id (cb-ops st))) :active))
           (let* ((res (cb-op-cancel st op-id))
                  (st1 (car res)))
             (and (equal (cdr res) :cancelled)
                  (equal (nth 1 (cb-op-get op-id (cb-ops st1))) :cancelled)
                  (not (member-equal op-id (cb-cancel-slots st1)))
                  (not (member-equal op-id (cb-timer-frames st1)))
                  (not (cb-payload-has-op-p op-id (cb-payload-handles st1)))))))

;; Theorem 3: Submit-vs-cancel race safety — when CL cancels concurrently during
;; FFI submission and performs the post-submit cancel check (`op-cancel`), the
;; submitted op STILL transitions to `:cancelled` with exact 0 leaked slots
;; across `op_cancellations`, `PreparedTokioSleep`, and `RegionalByteStore`,
;; leaving every other op untouched!
(defthm submit-vs-cancel-race-safe-with-zero-leaked-slots
  (implies (and (cb-state-p st)
                (posp op-id)
                (cb-op-kind-p kind)
                (natp payload-id)
                (not (cb-op-get op-id (cb-ops st)))
                (not (member-equal op-id (cb-cancel-slots st)))
                (not (member-equal op-id (cb-timer-frames st)))
                (not (cb-payload-has-op-p op-id (cb-payload-handles st)))
                (posp other-id)
                (not (equal other-id op-id)))
           (let* ((res (cb-submit-race-with-concurrent-cancel st op-id kind payload-id))
                  (st1 (car res)))
             (and (equal (cdr res) :cancelled)
                  (equal (nth 1 (cb-op-get op-id (cb-ops st1))) :cancelled)
                  (equal (cb-cancel-slots st1) (cb-cancel-slots st))
                  (equal (cb-timer-frames st1) (cb-timer-frames st))
                  (equal (cb-payload-handles st1) (cb-payload-handles st))
                  (equal (cb-op-get other-id (cb-ops st1))
                         (cb-op-get other-id (cb-ops st)))))))

;; Theorem 4A: Double-cancel is strictly idempotent and non-corrupting to all other active ops.
(defthm double-cancel-idempotent-and-non-corrupting
  (implies (and (cb-state-p st)
                (posp op-id)
                (cb-op-get op-id (cb-ops st))
                (eq (nth 1 (cb-op-get op-id (cb-ops st))) :active)
                (posp other-id)
                (not (equal other-id op-id)))
           (let* ((r1 (cb-op-cancel st op-id))
                  (s1 (car r1))
                  (r2 (cb-op-cancel s1 op-id)))
             (and (equal (cdr r1) :cancelled)
                  (equal (cdr r2) :already-cancelled)
                  (equal (car r2) s1)
                  (equal (cb-op-get other-id (cb-ops s1))
                         (cb-op-get other-id (cb-ops st)))
                  (iff (member-equal other-id (cb-cancel-slots s1))
                       (member-equal other-id (cb-cancel-slots st)))
                  (iff (member-equal other-id (cb-timer-frames s1))
                       (member-equal other-id (cb-timer-frames st)))
                  (equal (cb-payload-get other-id (cb-payload-handles s1))
                         (cb-payload-get other-id (cb-payload-handles st)))))))

;; Theorem 4B: Post-completion cancel is strictly idempotent and non-corrupting to all other active ops.
(defthm post-completion-cancel-idempotent-and-non-corrupting
  (implies (and (cb-state-p st)
                (posp op-id)
                (cb-op-get op-id (cb-ops st))
                (eq (nth 1 (cb-op-get op-id (cb-ops st))) :active)
                (posp other-id)
                (not (equal other-id op-id)))
           (let* ((rc (cb-complete-op st op-id))
                  (sc (car rc))
                  (rk (cb-op-cancel sc op-id)))
             (and (equal (cdr rc) :completed)
                  (equal (cdr rk) :already-completed)
                  (equal (car rk) sc)
                  (equal (cb-op-get other-id (cb-ops sc))
                         (cb-op-get other-id (cb-ops st)))
                  (iff (member-equal other-id (cb-cancel-slots sc))
                       (member-equal other-id (cb-cancel-slots st)))
                  (iff (member-equal other-id (cb-timer-frames sc))
                       (member-equal other-id (cb-timer-frames st)))
                  (equal (cb-payload-get other-id (cb-payload-handles sc))
                         (cb-payload-get other-id (cb-payload-handles st)))))))

;;; ===========================================================================
;;; Part 2: Bidirectional Rust <-> CL Linked Cancellation Token Symmetry
;;; ===========================================================================

(defun lc-state-p (st)
  "Linked cancellation pair `(list native-cancelled-p effect-cancelled-p linked-p)`."
  (and (true-listp st)
       (equal (len st) 3)
       (booleanp (nth 0 st))
       (booleanp (nth 1 st))
       (booleanp (nth 2 st))))

(defun make-lc-state (native-p effect-p linked-p)
  (list native-p effect-p linked-p))

(defun lc-native-cancelled-p (st) (nth 0 st))
(defun lc-effect-cancelled-p (st) (nth 1 st))
(defun lc-linked-p           (st) (nth 2 st))

(defun lc-propagate (st)
  "Model of bidirectional cancellation link across `effect::Cancellation` / `PreparedCancellationPool`:
when linked, cancellation on either token propagates bidirectionally to the other."
  (if (not (lc-linked-p st))
      st
    (let ((either (or (lc-native-cancelled-p st)
                      (lc-effect-cancelled-p st))))
      (make-lc-state (if either t nil) (if either t nil) t))))

(defun lc-establish-link (st)
  "Establish bidirectional cancellation link and immediately propagate requests."
  (lc-propagate (make-lc-state (lc-native-cancelled-p st)
                               (lc-effect-cancelled-p st)
                               t)))

(defun lc-cancel-native (st)
  (lc-propagate (make-lc-state t (lc-effect-cancelled-p st) (lc-linked-p st))))

(defun lc-cancel-effect (st)
  (lc-propagate (make-lc-state (lc-native-cancelled-p st) t (lc-linked-p st))))

(defun lc-step (st ev)
  (cond
    ((eq ev :cancel-native) (lc-cancel-native st))
    ((eq ev :cancel-effect) (lc-cancel-effect st))
    (t st)))

(defun lc-run-trace (st trace)
  (if (atom trace)
      st
    (lc-run-trace (lc-step st (car trace)) (cdr trace))))

;; Theorem 5A: Linked bidirectional cancellation symmetry —
;; cancelling native cancels effect AND cancelling effect cancels native.
(defthm linked-cancellation-bidirectional-symmetry
  (implies (and (lc-state-p st)
                (lc-linked-p st))
           (let ((after-native (lc-cancel-native st))
                 (after-effect (lc-cancel-effect st)))
             (and (equal (lc-native-cancelled-p after-native) t)
                  (equal (lc-effect-cancelled-p after-native) t)
                  (equal (lc-effect-cancelled-p after-effect) t)
                  (equal (lc-native-cancelled-p after-effect) t)))))

;; Theorem 5B: Once linked via `lc-establish-link`, token agreement
;; `(equal native-cancelled-p effect-cancelled-p)` and monotonicity hold
;; inductively across ANY trace of native/effect cancellation events.
(local
 (defthm lc-trace-preserves-symmetry-and-monotonicity
   (implies (and (lc-state-p st)
                 (lc-linked-p st)
                 (equal (lc-native-cancelled-p st) (lc-effect-cancelled-p st)))
            (let ((fin (lc-run-trace st trace)))
              (and (lc-state-p fin)
                   (lc-linked-p fin)
                   (equal (lc-native-cancelled-p fin) (lc-effect-cancelled-p fin))
                   (implies (lc-native-cancelled-p st)
                            (and (equal (lc-native-cancelled-p fin) t)
                                 (equal (lc-effect-cancelled-p fin) t))))))))

(defthm linked-cancellation-trace-symmetry-and-monotonicity
  (implies (lc-state-p st)
           (let* ((linked (lc-establish-link st))
                  (fin    (lc-run-trace linked trace)))
             (and (equal (lc-native-cancelled-p fin)
                         (lc-effect-cancelled-p fin))
                  (implies (or (lc-native-cancelled-p st)
                               (lc-effect-cancelled-p st))
                           (and (equal (lc-native-cancelled-p fin) t)
                                (equal (lc-effect-cancelled-p fin) t))))))
  :hints (("Goal"
           :use ((:instance lc-trace-preserves-symmetry-and-monotonicity
                            (st (lc-establish-link st))))
           :in-theory (disable lc-trace-preserves-symmetry-and-monotonicity
                               lc-run-trace))))
