;;;; cl/formal/models/observability-nonleakage-proofs.lisp
;;;;
;;;; Domain 25 Inductive Proofs over
;;;; `cl/formal/kernels/observability-policy-kernel.lisp`:
;;;; 1. Single-Gate Non-Bypass & Sidecar Absence (per-record + inductive batch)
;;;; 2. Parent->Child Span Tree Acyclicity & Cross-FFI Trace Conservation
;;;;    (inductively preserved by `obs-open-root-span`, `obs-open-child-span`,
;;;;    multi-step forest traces, plus root-termination & root-trace equality)
;;;; 3. Sensitive-Field Redaction Non-Leakage & Idempotence
;;;; 4. Severity Preservation & Protected ERROR/WARN Ring Lane Non-Eviction
;;;;    (single push + inductive low-severity burst + capacity bounds)
;;;; 5. Ordered OTel Shutdown Conservation (`(:logs :traces :metrics)` unique
;;;;    validity + inductive `exported + discarded == enqueued`)
;;;; 6. InFlightOp / TrackedTask State-Machine Conservation & Per-Execution
;;;;    Trace Isolation (no direct skip to `:retired`, seal iff 0 active,
;;;;    inductive multi-execution trace isolation)
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/observability-policy-kernel")

;;; ===========================================================================
;;; Section 1: Single-Gate Non-Bypass & Sidecar Absence
;;; ===========================================================================

(defthm obs-single-gate-non-bypass-and-sidecar-absence
  (and (implies (not allowed-p)
                (equal (mandrill-formal-kernels::obs-single-gate-emit
                        allowed-p level severity-ok-p)
                       (list 0 0)))
       (implies (not (mandrill-formal-kernels::obs-level-p level))
                (equal (mandrill-formal-kernels::obs-single-gate-emit
                        allowed-p level severity-ok-p)
                       (list 0 0)))
       (implies (not severity-ok-p)
                (equal (mandrill-formal-kernels::obs-single-gate-emit
                        allowed-p level severity-ok-p)
                       (list 0 0)))
       (implies (and allowed-p
                     (mandrill-formal-kernels::obs-level-p level)
                     severity-ok-p)
                (equal (mandrill-formal-kernels::obs-single-gate-emit
                        allowed-p level severity-ok-p)
                       (list 1 1)))
       (equal (mandrill-formal-kernels::obs-sidecar-hook-allowed-p hook-name)
              nil)))

(defun obs-all-denied-p (batch)
  (if (atom batch)
      t
    (and (not (nth 0 (car batch)))
         (obs-all-denied-p (cdr batch)))))

(defun obs-batch-emitted-count (batch)
  (if (atom batch)
      0
    (+ (nth 0 (mandrill-formal-kernels::obs-single-gate-emit
               (nth 0 (car batch))
               (nth 1 (car batch))
               (nth 2 (car batch))))
       (obs-batch-emitted-count (cdr batch)))))

(defun obs-batch-alloc-steps (batch)
  (if (atom batch)
      0
    (+ (nth 1 (mandrill-formal-kernels::obs-single-gate-emit
               (nth 0 (car batch))
               (nth 1 (car batch))
               (nth 2 (car batch))))
       (obs-batch-alloc-steps (cdr batch)))))

(defthm obs-single-gate-denied-batch-zero-emissions-and-allocs
  (implies (obs-all-denied-p batch)
           (and (equal (obs-batch-emitted-count batch) 0)
                (equal (obs-batch-alloc-steps batch) 0))))

;;; ===========================================================================
;;; Section 2: Parent->Child Span Tree Acyclicity & Cross-FFI Trace Conservation
;;; ===========================================================================

(local
 (defthm obs-span-node-p-of-find-span-model
   (implies (and (mandrill-formal-kernels::obs-span-forest-p forest)
                 (mandrill-formal-kernels::obs-find-span span-id forest))
            (mandrill-formal-kernels::obs-span-node-p
             (mandrill-formal-kernels::obs-find-span span-id forest)))))

(local
 (defthm obs-find-span-field-props
   (implies (and (mandrill-formal-kernels::obs-span-forest-p forest)
                 (mandrill-formal-kernels::obs-find-span span-id forest))
            (let ((n (mandrill-formal-kernels::obs-find-span span-id forest)))
              (and (posp (nth 0 n))
                   (< (nth 0 n) 18446744073709551616)
                   (natp (nth 1 n))
                   (< (nth 1 n) 18446744073709551616)
                   (natp (nth 2 n))
                   (< (nth 2 n) 18446744073709551616)
                   (natp (nth 3 n))
                   (< (nth 3 n) 18446744073709551616)
                   (or (> (nth 2 n) 0) (> (nth 3 n) 0))
                   (natp (nth 4 n)))))
   :hints (("Goal" :use ((:instance obs-span-node-p-of-find-span-model))
                   :in-theory (disable obs-span-node-p-of-find-span-model)))))

(local
 (defthm obs-find-span-id-matches
   (implies (and (mandrill-formal-kernels::obs-span-forest-p forest)
                 (mandrill-formal-kernels::obs-find-span span-id forest))
            (equal (nth 0 (mandrill-formal-kernels::obs-find-span span-id forest))
                   span-id))))

(local
 (defthm obs-find-span-of-cons-fresh-existing
   (implies (and (mandrill-formal-kernels::obs-span-node-p new-node)
                 (mandrill-formal-kernels::obs-span-forest-p forest)
                 (null (mandrill-formal-kernels::obs-find-span
                        (mandrill-formal-kernels::obs-span-id new-node)
                        forest))
                 (mandrill-formal-kernels::obs-find-span target-id forest))
            (equal (mandrill-formal-kernels::obs-find-span target-id (cons new-node forest))
                   (mandrill-formal-kernels::obs-find-span target-id forest)))))

(local
 (defthm obs-node-acyclic-link-preserved-by-fresh-cons
   (implies (and (mandrill-formal-kernels::obs-span-node-p new-node)
                 (mandrill-formal-kernels::obs-span-forest-p forest)
                 (null (mandrill-formal-kernels::obs-find-span
                        (mandrill-formal-kernels::obs-span-id new-node)
                        forest))
                 (mandrill-formal-kernels::obs-node-acyclic-link-p node forest))
            (mandrill-formal-kernels::obs-node-acyclic-link-p node (cons new-node forest)))))

(local
 (defthm obs-all-nodes-acyclic-preserved-by-fresh-cons
   (implies (and (mandrill-formal-kernels::obs-span-node-p new-node)
                 (mandrill-formal-kernels::obs-span-forest-p forest)
                 (null (mandrill-formal-kernels::obs-find-span
                        (mandrill-formal-kernels::obs-span-id new-node)
                        forest))
                 (mandrill-formal-kernels::obs-all-nodes-acyclic-p nodes forest))
            (mandrill-formal-kernels::obs-all-nodes-acyclic-p nodes (cons new-node forest)))))

(local
 (defthm obs-node-trace-conserved-preserved-by-fresh-cons
   (implies (and (mandrill-formal-kernels::obs-span-node-p new-node)
                 (mandrill-formal-kernels::obs-span-forest-p forest)
                 (null (mandrill-formal-kernels::obs-find-span
                        (mandrill-formal-kernels::obs-span-id new-node)
                        forest))
                 (mandrill-formal-kernels::obs-node-trace-conserved-p node forest))
            (mandrill-formal-kernels::obs-node-trace-conserved-p node (cons new-node forest)))))

(local
 (defthm obs-all-nodes-trace-conserved-preserved-by-fresh-cons
   (implies (and (mandrill-formal-kernels::obs-span-node-p new-node)
                 (mandrill-formal-kernels::obs-span-forest-p forest)
                 (null (mandrill-formal-kernels::obs-find-span
                        (mandrill-formal-kernels::obs-span-id new-node)
                        forest))
                 (mandrill-formal-kernels::obs-all-nodes-trace-conserved-p nodes forest))
            (mandrill-formal-kernels::obs-all-nodes-trace-conserved-p nodes (cons new-node forest)))))

(defthm obs-open-root-span-preserves-acyclic-and-trace
  (implies (and (mandrill-formal-kernels::obs-span-forest-acyclic-p forest)
                (mandrill-formal-kernels::obs-trace-conserved-p forest)
                (equal (car (mandrill-formal-kernels::obs-open-root-span
                             forest span-id trace-hi trace-lo))
                       :ok))
           (let ((next (cadr (mandrill-formal-kernels::obs-open-root-span
                              forest span-id trace-hi trace-lo))))
             (and (mandrill-formal-kernels::obs-span-forest-acyclic-p next)
                  (mandrill-formal-kernels::obs-trace-conserved-p next)))))

(defthm obs-open-child-span-preserves-acyclic-and-trace
  (implies (and (mandrill-formal-kernels::obs-span-forest-acyclic-p forest)
                (mandrill-formal-kernels::obs-trace-conserved-p forest)
                (equal (car (mandrill-formal-kernels::obs-open-child-span
                             forest span-id parent-id))
                       :ok))
           (let* ((next (cadr (mandrill-formal-kernels::obs-open-child-span
                               forest span-id parent-id)))
                  (parent (mandrill-formal-kernels::obs-find-span parent-id forest))
                  (child  (car next)))
             (and (mandrill-formal-kernels::obs-span-forest-acyclic-p next)
                  (mandrill-formal-kernels::obs-trace-conserved-p next)
                  (mandrill-formal-kernels::obs-child-trace-pair-valid-p
                   (mandrill-formal-kernels::obs-span-trace-hi parent)
                   (mandrill-formal-kernels::obs-span-trace-lo parent)
                   (mandrill-formal-kernels::obs-span-id parent)
                   (mandrill-formal-kernels::obs-span-trace-hi child)
                   (mandrill-formal-kernels::obs-span-trace-lo child)
                   (mandrill-formal-kernels::obs-span-id child))
                  (equal (mandrill-formal-kernels::obs-span-depth child)
                         (+ (mandrill-formal-kernels::obs-span-depth parent) 1)))))
  :hints (("Goal" :use ((:instance obs-find-span-field-props (span-id parent-id))))))

(defun obs-run-span-ops (ops forest)
  "Inductively apply a sequence of `(:root sid hi lo)` and `(:child sid pid)` steps."
  (if (atom ops)
      forest
    (let* ((op (car ops))
           (tag (nth 0 op))
           (res (cond
                  ((eq tag :root)
                   (mandrill-formal-kernels::obs-open-root-span
                    forest (nth 1 op) (nth 2 op) (nth 3 op)))
                  ((eq tag :child)
                   (mandrill-formal-kernels::obs-open-child-span
                    forest (nth 1 op) (nth 2 op)))
                  (t (list :err :unknown-op))))
           (next (if (equal (car res) :ok) (cadr res) forest)))
      (obs-run-span-ops (cdr ops) next))))

(defthm obs-span-forest-trace-inductive-acyclicity-and-conservation
  (implies (and (mandrill-formal-kernels::obs-span-forest-acyclic-p forest)
                (mandrill-formal-kernels::obs-trace-conserved-p forest))
           (and (mandrill-formal-kernels::obs-span-forest-acyclic-p
                 (obs-run-span-ops ops forest))
                (mandrill-formal-kernels::obs-trace-conserved-p
                 (obs-run-span-ops ops forest))))
  :hints (("Goal" :induct (obs-run-span-ops ops forest)
                  :in-theory (disable mandrill-formal-kernels::obs-open-root-span
                                      mandrill-formal-kernels::obs-open-child-span
                                      mandrill-formal-kernels::obs-span-forest-acyclic-p
                                      mandrill-formal-kernels::obs-trace-conserved-p))))

(defun obs-chain-root (node forest fuel)
  "Follow `parent-id` links up to `fuel` steps to reach the root span."
  (declare (xargs :measure (nfix fuel)))
  (if (or (not (mandrill-formal-kernels::obs-span-node-p node))
          (not (mandrill-formal-kernels::obs-span-forest-p forest)))
      nil
    (let ((pid (mandrill-formal-kernels::obs-span-parent-id node)))
      (cond
        ((equal pid 0) node)
        ((not (posp fuel)) nil)
        (t
         (let ((parent (mandrill-formal-kernels::obs-find-span pid forest)))
           (if (null parent)
               nil
             (obs-chain-root parent forest (- fuel 1)))))))))

(local
 (defthm obs-find-span-in-all-nodes-trace-conserved
   (implies (and (mandrill-formal-kernels::obs-all-nodes-trace-conserved-p nodes forest)
                 (mandrill-formal-kernels::obs-find-span span-id nodes))
            (mandrill-formal-kernels::obs-node-trace-conserved-p
             (mandrill-formal-kernels::obs-find-span span-id nodes)
             forest))))

(local
 (defthm obs-find-span-depth-natp-model
   (implies (and (mandrill-formal-kernels::obs-span-forest-p forest)
                 (mandrill-formal-kernels::obs-find-span span-id forest))
            (and (integerp (nth 4 (mandrill-formal-kernels::obs-find-span span-id forest)))
                 (<= 0 (nth 4 (mandrill-formal-kernels::obs-find-span span-id forest)))))
   :rule-classes ((:forward-chaining
                   :trigger-terms ((mandrill-formal-kernels::obs-find-span span-id forest)))
                  :rewrite)
   :hints (("Goal" :use ((:instance obs-find-span-field-props))))))

(local
 (defthm obs-span-node-depth-natp-model
   (implies (mandrill-formal-kernels::obs-span-node-p node)
            (and (integerp (nth 4 node))
                 (<= 0 (nth 4 node))))
   :rule-classes (:forward-chaining :rewrite)))

(local
 (defthm obs-chain-root-inductive-helper
   (implies (and (mandrill-formal-kernels::obs-trace-conserved-p forest)
                 (mandrill-formal-kernels::obs-span-node-p node)
                 (mandrill-formal-kernels::obs-node-trace-conserved-p node forest)
                 (natp fuel)
                 (<= (mandrill-formal-kernels::obs-span-depth node) fuel))
            (let ((root (obs-chain-root node forest fuel)))
              (and (mandrill-formal-kernels::obs-span-node-p root)
                   (equal (mandrill-formal-kernels::obs-span-parent-id root) 0)
                   (equal (mandrill-formal-kernels::obs-span-depth root) 0)
                   (equal (mandrill-formal-kernels::obs-span-trace-hi root)
                          (mandrill-formal-kernels::obs-span-trace-hi node))
                   (equal (mandrill-formal-kernels::obs-span-trace-lo root)
                          (mandrill-formal-kernels::obs-span-trace-lo node)))))
   :hints (("Goal" :induct (obs-chain-root node forest fuel)
                   :in-theory (disable mandrill-formal-kernels::obs-span-node-p)))))

(defthm obs-span-ancestor-chain-reaches-root-with-conserved-trace
  (implies (and (mandrill-formal-kernels::obs-trace-conserved-p forest)
                (mandrill-formal-kernels::obs-find-span span-id forest))
           (let* ((node (mandrill-formal-kernels::obs-find-span span-id forest))
                  (root (obs-chain-root node forest
                                        (mandrill-formal-kernels::obs-span-depth node))))
             (and (mandrill-formal-kernels::obs-span-node-p root)
                  (equal (mandrill-formal-kernels::obs-span-parent-id root) 0)
                  (equal (mandrill-formal-kernels::obs-span-depth root) 0)
                  (equal (mandrill-formal-kernels::obs-span-trace-hi root)
                         (mandrill-formal-kernels::obs-span-trace-hi node))
                  (equal (mandrill-formal-kernels::obs-span-trace-lo root)
                         (mandrill-formal-kernels::obs-span-trace-lo node)))))
  :hints (("Goal" :use ((:instance obs-chain-root-inductive-helper
                                   (node (mandrill-formal-kernels::obs-find-span span-id forest))
                                   (fuel (mandrill-formal-kernels::obs-span-depth
                                          (mandrill-formal-kernels::obs-find-span span-id forest))))))))

;;; ===========================================================================
;;; Section 3: Sensitive-Field Redaction Non-Leakage & Idempotence
;;; ===========================================================================

(defthm obs-redact-fields-non-leakage
  (mandrill-formal-kernels::obs-record-safe-p
   (mandrill-formal-kernels::obs-redact-fields fields))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::obs-sensitive-key-p))))

(defthm obs-redact-fields-idempotent
  (equal (mandrill-formal-kernels::obs-redact-fields
          (mandrill-formal-kernels::obs-redact-fields fields))
         (mandrill-formal-kernels::obs-redact-fields fields))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::obs-sensitive-key-p))))

(defthm obs-redact-kv-preserves-nonsensitive
  (implies (and (mandrill-formal-kernels::obs-kv-p kv)
                (not (mandrill-formal-kernels::obs-sensitive-key-p (car kv))))
           (equal (mandrill-formal-kernels::obs-redact-kv kv) kv))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::obs-sensitive-key-p))))

(defthm obs-sensitive-key-redaction-concrete-coverage
  (and (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "passwords" "s3cr3t"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "PASSWD" "s3cr3t"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "access_token" "tok"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "client_secret" "sec"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "Cookie" "sid=1"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "Set-Cookie" "sid=1"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "Authorization" "Bearer x"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "x-csrf-token" "c"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "mfa_code" "123456"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "TOTP" "654321"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "sql_param" "v"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "bind_param" "v"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "param" "v"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "pii_name" "Jane"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "Email" "a@b.c"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "ssn" "000-00-0000"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "credit_card" "4111"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "session_id_raw" "raw"))) "[REDACTED]")
       (equal (cdr (mandrill-formal-kernels::obs-redact-kv (cons "http.route" "/orders"))) "/orders")))

;;; ===========================================================================
;;; Section 4: Severity Preservation & Protected ERROR/WARN Ring Non-Eviction
;;; ===========================================================================

(defthm obs-level-rank-order-and-protected-classification
  (and (equal (mandrill-formal-kernels::obs-level-rank :trace) 0)
       (equal (mandrill-formal-kernels::obs-level-rank :debug) 1)
       (equal (mandrill-formal-kernels::obs-level-rank :info)  2)
       (equal (mandrill-formal-kernels::obs-level-rank :warn)  3)
       (equal (mandrill-formal-kernels::obs-level-rank :error) 4)
       (implies (mandrill-formal-kernels::obs-level-p lvl)
                (iff (mandrill-formal-kernels::obs-protected-severity-p lvl)
                     (>= (mandrill-formal-kernels::obs-level-rank lvl) 3)))))

(local
 (defthm obs-len-of-take-first-upper-bound
   (implies (natp n)
            (<= (len (mandrill-formal-kernels::obs-take-first n xs)) n))))

(local
 (defthm obs-protected-lane-p-of-take-first
   (implies (mandrill-formal-kernels::obs-protected-lane-p xs)
            (mandrill-formal-kernels::obs-protected-lane-p
             (mandrill-formal-kernels::obs-take-first n xs)))))

(local
 (defthm obs-low-lane-p-of-take-first
   (implies (mandrill-formal-kernels::obs-low-lane-p xs)
            (mandrill-formal-kernels::obs-low-lane-p
             (mandrill-formal-kernels::obs-take-first n xs)))))

(defthm obs-ring-push-preserves-ring-and-capacity-bounds
  (implies (mandrill-formal-kernels::obs-ring-p ring)
           (let ((next (mandrill-formal-kernels::obs-ring-push-protected ring entry)))
             (and (mandrill-formal-kernels::obs-ring-p next)
                  (<= (len (mandrill-formal-kernels::obs-ring-protected-lane next))
                      (mandrill-formal-kernels::obs-ring-protected-cap next))
                  (<= (len (mandrill-formal-kernels::obs-ring-low-lane next))
                      (mandrill-formal-kernels::obs-ring-low-cap next))))))

(local
 (defthm obs-take-first-of-cons-posp
   (implies (posp n)
            (equal (mandrill-formal-kernels::obs-take-first n (cons x xs))
                   (cons x (mandrill-formal-kernels::obs-take-first (- n 1) xs))))))

(defthm obs-ring-protected-severity-preserved-verbatim
  (implies (and (mandrill-formal-kernels::obs-ring-p ring)
                (mandrill-formal-kernels::obs-ring-entry-p entry)
                (mandrill-formal-kernels::obs-protected-severity-p
                 (mandrill-formal-kernels::obs-ring-entry-level entry)))
           (let ((prot (mandrill-formal-kernels::obs-ring-protected-lane
                        (mandrill-formal-kernels::obs-ring-push-protected ring entry))))
             (and (consp prot)
                  (equal (car prot) entry)
                  (equal (mandrill-formal-kernels::obs-ring-entry-level (car prot))
                         (mandrill-formal-kernels::obs-ring-entry-level entry))))))

(defthm obs-ring-low-severity-push-never-modifies-protected-lane
  (implies (and (mandrill-formal-kernels::obs-ring-p ring)
                (mandrill-formal-kernels::obs-ring-entry-p entry)
                (not (mandrill-formal-kernels::obs-protected-severity-p
                      (mandrill-formal-kernels::obs-ring-entry-level entry))))
           (equal (mandrill-formal-kernels::obs-ring-protected-lane
                   (mandrill-formal-kernels::obs-ring-push-protected ring entry))
                  (mandrill-formal-kernels::obs-ring-protected-lane ring))))

(defun obs-all-low-severity-entries-p (entries)
  (if (atom entries)
      t
    (and (mandrill-formal-kernels::obs-ring-entry-p (car entries))
         (not (mandrill-formal-kernels::obs-protected-severity-p
               (mandrill-formal-kernels::obs-ring-entry-level (car entries))))
         (obs-all-low-severity-entries-p (cdr entries)))))

(defun obs-ring-push-burst (ring entries)
  (if (atom entries)
      ring
    (obs-ring-push-burst
     (mandrill-formal-kernels::obs-ring-push-protected ring (car entries))
     (cdr entries))))

(defthm obs-ring-low-severity-burst-non-eviction
  (implies (and (mandrill-formal-kernels::obs-ring-p ring)
                (obs-all-low-severity-entries-p entries))
           (and (mandrill-formal-kernels::obs-ring-p (obs-ring-push-burst ring entries))
                (equal (mandrill-formal-kernels::obs-ring-protected-lane
                        (obs-ring-push-burst ring entries))
                       (mandrill-formal-kernels::obs-ring-protected-lane ring))))
  :hints (("Goal" :induct (obs-ring-push-burst ring entries)
                  :in-theory (disable mandrill-formal-kernels::obs-ring-push-protected
                                      mandrill-formal-kernels::obs-ring-p
                                      mandrill-formal-kernels::obs-ring-protected-lane))))

;;; ===========================================================================
;;; Section 5: Ordered OTel Shutdown Conservation
;;; ===========================================================================

(defthm obs-shutdown-order-unique-validity
  (and (iff (mandrill-formal-kernels::obs-shutdown-order-valid-p order)
            (equal order '(:logs :traces :metrics)))
       (not (mandrill-formal-kernels::obs-shutdown-order-valid-p '(:traces :logs :metrics)))
       (not (mandrill-formal-kernels::obs-shutdown-order-valid-p '(:metrics :traces :logs)))
       (not (mandrill-formal-kernels::obs-shutdown-order-valid-p '(:logs :metrics :traces)))
       (not (mandrill-formal-kernels::obs-shutdown-order-valid-p '(:traces :metrics :logs)))
       (not (mandrill-formal-kernels::obs-shutdown-order-valid-p '(:metrics :logs :traces)))
       (not (mandrill-formal-kernels::obs-shutdown-order-valid-p nil))))

(defun obs-run-drain-ops (ops enqueued exported discarded)
  "Inductively step batch queue accounting across `:enqueue`, `:export`, and `:discard`."
  (if (atom ops)
      (list enqueued exported discarded)
    (let ((op (car ops)))
      (cond
        ((eq op :enqueue)
         (obs-run-drain-ops (cdr ops) (+ enqueued 1) exported discarded))
        ((and (eq op :export) (< (+ exported discarded) enqueued))
         (obs-run-drain-ops (cdr ops) enqueued (+ exported 1) discarded))
        ((and (eq op :discard) (< (+ exported discarded) enqueued))
         (obs-run-drain-ops (cdr ops) enqueued exported (+ discarded 1)))
        (t
         (obs-run-drain-ops (cdr ops) enqueued exported discarded))))))

(local
 (defthm obs-run-drain-ops-maintains-bound
   (implies (and (natp enqueued)
                 (natp exported)
                 (natp discarded)
                 (<= (+ exported discarded) enqueued))
            (let ((st (obs-run-drain-ops ops enqueued exported discarded)))
              (and (natp (nth 0 st))
                   (natp (nth 1 st))
                   (natp (nth 2 st))
                   (<= (+ (nth 1 st) (nth 2 st)) (nth 0 st)))))))

(defthm obs-ordered-shutdown-drain-conservation
  (implies (and (natp enqueued)
                (natp exported)
                (natp discarded)
                (<= (+ exported discarded) enqueued))
           (let* ((st (obs-run-drain-ops ops enqueued exported discarded))
                  (enq (nth 0 st))
                  (exp (nth 1 st))
                  (fin (mandrill-formal-kernels::obs-drain-finalize enq exp)))
             (and (equal (car fin) :ok)
                  (mandrill-formal-kernels::obs-drain-conserved-p
                   (nth 0 (cadr fin))
                   (nth 1 (cadr fin))
                   (nth 2 (cadr fin)))))))

;;; ===========================================================================
;;; Section 6: InFlightOp / TrackedTask Conservation & Per-Execution Isolation
;;; ===========================================================================

(defthm obs-task-state-machine-no-invalid-skip-and-terminal-retire
  (and (not (equal (mandrill-formal-kernels::obs-task-step :pending-worker ev)
                   (list :ok :retired)))
       (not (equal (mandrill-formal-kernels::obs-task-step :running ev)
                   (list :ok :retired)))
       (not (equal (mandrill-formal-kernels::obs-task-step :awaiting-cl-reverse ev)
                   (list :ok :retired)))
       (equal (car (mandrill-formal-kernels::obs-task-step :retired ev))
              :err)
       (implies (equal (car (mandrill-formal-kernels::obs-task-step st ev)) :ok)
                (mandrill-formal-kernels::obs-task-state-p
                 (cadr (mandrill-formal-kernels::obs-task-step st ev))))))

(defun obs-run-task-trace (st events)
  (declare (xargs :measure (len events)))
  (if (atom events)
      st
    (let ((res (mandrill-formal-kernels::obs-task-step st (car events))))
      (if (equal (car res) :ok)
          (obs-run-task-trace (cadr res) (cdr events))
        st))))

(defthm obs-task-trace-preserves-valid-state
  (implies (mandrill-formal-kernels::obs-task-state-p st)
           (mandrill-formal-kernels::obs-task-state-p (obs-run-task-trace st events))))

(defthm obs-task-canonical-lifecycle-paths-reach-retired
  (and (equal (obs-run-task-trace :pending-worker
                                  '(:worker-start :complete :claim))
              :retired)
       (equal (obs-run-task-trace :pending-worker
                                  '(:worker-start :await-cl-reverse :cl-reverse-resume
                                    :await-cl-reverse :cl-reverse-resume :complete :claim))
              :retired)
       (equal (obs-run-task-trace :pending-worker
                                  '(:cancel :cancel-drain))
              :retired)
       (equal (obs-run-task-trace :pending-worker
                                  '(:worker-start :await-cl-reverse :cancel :cancel-drain))
              :retired)))

(defthm obs-tasks-can-seal-iff-zero-active
  (implies (mandrill-formal-kernels::obs-task-state-list-p tasks)
           (iff (mandrill-formal-kernels::obs-tasks-can-seal-p tasks)
                (equal (mandrill-formal-kernels::obs-task-active-count tasks) 0))))

(local
 (defthm obs-exec-get-after-set-same
   (implies (and (posp exec-id)
                 (mandrill-formal-kernels::obs-trace-quad-p quad)
                 (mandrill-formal-kernels::obs-exec-trace-map-p trace-map))
            (equal (mandrill-formal-kernels::obs-exec-get-trace
                    exec-id
                    (mandrill-formal-kernels::obs-exec-set-trace exec-id quad trace-map))
                   quad))))

(local
 (defthm obs-exec-get-after-set-other
   (implies (and (posp exec-a)
                 (posp exec-b)
                 (not (equal exec-a exec-b))
                 (mandrill-formal-kernels::obs-trace-quad-p quad)
                 (mandrill-formal-kernels::obs-exec-trace-map-p trace-map))
            (equal (mandrill-formal-kernels::obs-exec-get-trace
                    exec-b
                    (mandrill-formal-kernels::obs-exec-set-trace exec-a quad trace-map))
                   (mandrill-formal-kernels::obs-exec-get-trace exec-b trace-map)))))

(defthm obs-per-execution-trace-isolation
  (implies (and (posp exec-a)
                (posp exec-b)
                (not (equal exec-a exec-b))
                (mandrill-formal-kernels::obs-trace-quad-p new-quad-a)
                (mandrill-formal-kernels::obs-exec-trace-map-p trace-map))
           (mandrill-formal-kernels::obs-trace-isolated-p
            exec-a exec-b new-quad-a trace-map)))

(defun obs-other-exec-updates-p (target-exec updates)
  (if (atom updates)
      t
    (and (consp (car updates))
         (posp (caar updates))
         (not (equal (caar updates) target-exec))
         (mandrill-formal-kernels::obs-trace-quad-p (cdar updates))
         (obs-other-exec-updates-p target-exec (cdr updates)))))

(defun obs-apply-trace-updates (updates trace-map)
  (if (atom updates)
      trace-map
    (obs-apply-trace-updates
     (cdr updates)
     (mandrill-formal-kernels::obs-exec-set-trace
      (caar updates) (cdar updates) trace-map))))

(local
 (defthm obs-exec-trace-map-p-of-set-trace-model
   (implies (and (posp exec-id)
                 (mandrill-formal-kernels::obs-trace-quad-p quad)
                 (mandrill-formal-kernels::obs-exec-trace-map-p trace-map))
            (mandrill-formal-kernels::obs-exec-trace-map-p
             (mandrill-formal-kernels::obs-exec-set-trace exec-id quad trace-map)))))

(defthm obs-inductive-other-executions-preserve-trace-quad
  (implies (and (posp target-exec)
                (mandrill-formal-kernels::obs-exec-trace-map-p trace-map)
                (obs-other-exec-updates-p target-exec updates))
           (equal (mandrill-formal-kernels::obs-exec-get-trace
                   target-exec
                   (obs-apply-trace-updates updates trace-map))
                  (mandrill-formal-kernels::obs-exec-get-trace target-exec trace-map)))
  :hints (("Goal" :induct (obs-apply-trace-updates updates trace-map))))
