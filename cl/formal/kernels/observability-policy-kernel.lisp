;;;; cl/formal/kernels/observability-policy-kernel.lisp
;;;;
;;;; Domain 25: Guard-verified pure ANSI-CL Observability Policy, Span Forest
;;;; Acyclicity & Cross-FFI Trace Conservation, Sensitive-Field Redaction,
;;;; Protected ERROR/WARN Ring Lane, Ordered OTel Shutdown Conservation, and
;;;; InFlightOp / TrackedTask Lifecycle & Per-Execution Trace Isolation kernel.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively into SBCL via `kernel-compat.lisp` with ZERO ACL2
;;;; runtime dependencies.

(in-package "MANDRILL-FORMAL-KERNELS")

(include-book "tracing-filter-kernel")

(local
 (defthm obs-characterp-of-char
   (implies (and (stringp s) (natp i) (< i (length s)))
            (characterp (char s i)))))

(local (in-theory (disable char)))

;;; Constants -----------------------------------------------------------------

(defun obs-u64-limit ()
  "Exclusive upper bound `2^64` for unsigned 64-bit W3C trace/span identifiers."
  (declare (xargs :guard t :verify-guards t))
  18446744073709551616)

;;; 1. Severity Levels, Single-Gate Filter Authorization, & Sidecar Absence ---

(defun obs-level-p (lvl)
  "Valid observability record severity levels."
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal lvl '(:trace :debug :info :warn :error))
      t
    nil))

(defun obs-level-rank (lvl)
  "Monotonic severity rank (`:trace` 0, `:debug` 1, `:info` 2, `:warn` 3, `:error` 4)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((eq lvl :trace) 0)
    ((eq lvl :debug) 1)
    ((eq lvl :info)  2)
    ((eq lvl :warn)  3)
    ((eq lvl :error) 4)
    (t               0)))

(defun obs-protected-severity-p (lvl)
  "True iff `lvl` is a protected high-signal severity (`:warn` or `:error`)."
  (declare (xargs :guard t :verify-guards t))
  (if (or (eq lvl :warn) (eq lvl :error))
      t
    nil))

(defun obs-single-gate-emit (allowed-p level severity-ok-p)
  "Single-gate observability filter admission returning `(emitted-count alloc-steps)`.
   When `allowed-p` is NIL (or `level`/`severity-ok-p` fails), unconditionally returns
   `'(0 0)` with zero sidecar path and zero allocation steps."
  (declare (xargs :guard t :verify-guards t))
  (if (and allowed-p (obs-level-p level) severity-ok-p)
      (list 1 1)
    (list 0 0)))

(defun obs-sidecar-hook-allowed-p (hook-name)
  "Unconditionally return NIL: out-of-band sidecar loggers and ambient trace hooks
   are permanently prohibited; every signal flows through the single-gate OTel pipeline."
  (declare (xargs :guard t :verify-guards t)
           (ignore hook-name))
  nil)

;;; 2. Parent->Child Span Forest & Cross-FFI Trace Conservation ---------------

(defun obs-span-node-p (node)
  "5-tuple `(span-id parent-id trace-hi trace-lo depth)` representing one span node."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp node)
       (equal (len node) 5)
       (posp (nth 0 node))
       (< (nth 0 node) (obs-u64-limit))
       (natp (nth 1 node))
       (< (nth 1 node) (obs-u64-limit))
       (natp (nth 2 node))
       (< (nth 2 node) (obs-u64-limit))
       (natp (nth 3 node))
       (< (nth 3 node) (obs-u64-limit))
       (or (> (nth 2 node) 0) (> (nth 3 node) 0))
       (natp (nth 4 node))))

(defun make-obs-span-node (span-id parent-id trace-hi trace-lo depth)
  "Construct a validated 5-tuple span node."
  (declare (xargs :guard (and (posp span-id) (< span-id (obs-u64-limit))
                              (natp parent-id) (< parent-id (obs-u64-limit))
                              (natp trace-hi) (< trace-hi (obs-u64-limit))
                              (natp trace-lo) (< trace-lo (obs-u64-limit))
                              (or (> trace-hi 0) (> trace-lo 0))
                              (natp depth))
                  :verify-guards t))
  (list span-id parent-id trace-hi trace-lo depth))

(defun obs-span-id (node)
  (declare (xargs :guard (obs-span-node-p node) :verify-guards t))
  (nth 0 node))

(defun obs-span-parent-id (node)
  (declare (xargs :guard (obs-span-node-p node) :verify-guards t))
  (nth 1 node))

(defun obs-span-trace-hi (node)
  (declare (xargs :guard (obs-span-node-p node) :verify-guards t))
  (nth 2 node))

(defun obs-span-trace-lo (node)
  (declare (xargs :guard (obs-span-node-p node) :verify-guards t))
  (nth 3 node))

(defun obs-span-depth (node)
  (declare (xargs :guard (obs-span-node-p node) :verify-guards t))
  (nth 4 node))

(defun obs-span-forest-p (forest)
  "Proper list of validated `obs-span-node-p` span nodes."
  (declare (xargs :guard t :verify-guards t))
  (if (atom forest)
      (null forest)
    (and (obs-span-node-p (car forest))
         (obs-span-forest-p (cdr forest)))))

(local
 (defthm obs-span-forest-p-car-node
   (implies (and (obs-span-forest-p forest) (consp forest))
            (obs-span-node-p (car forest)))))

(local
 (defthm obs-span-forest-p-cdr
   (implies (and (obs-span-forest-p forest) (consp forest))
            (obs-span-forest-p (cdr forest)))))

(defun obs-find-span (span-id forest)
  "Lookup span node by `span-id` in `forest`, or NIL if absent."
  (declare (xargs :guard (and (natp span-id) (obs-span-forest-p forest))
                  :verify-guards t))
  (cond
    ((atom forest) nil)
    ((equal (obs-span-id (car forest)) span-id) (car forest))
    (t (obs-find-span span-id (cdr forest)))))

(local
 (defthm obs-span-node-accessors-types
   (implies (obs-span-node-p node)
            (and (posp (obs-span-id node))
                 (< (obs-span-id node) (obs-u64-limit))
                 (natp (obs-span-parent-id node))
                 (< (obs-span-parent-id node) (obs-u64-limit))
                 (natp (obs-span-trace-hi node))
                 (< (obs-span-trace-hi node) (obs-u64-limit))
                 (natp (obs-span-trace-lo node))
                 (< (obs-span-trace-lo node) (obs-u64-limit))
                 (or (> (obs-span-trace-hi node) 0)
                     (> (obs-span-trace-lo node) 0))
                 (natp (obs-span-depth node))))
   :rule-classes (:rewrite :forward-chaining)))

(local
 (defthm obs-span-node-p-of-find-span
   (implies (and (obs-span-forest-p forest)
                 (obs-find-span span-id forest))
            (obs-span-node-p (obs-find-span span-id forest)))))

(local (in-theory (disable obs-span-node-p obs-span-id obs-span-parent-id
                           obs-span-trace-hi obs-span-trace-lo obs-span-depth)))

(defun obs-span-ids-unique-p (forest)
  "Every node in `forest` has a distinct `span-id`."
  (declare (xargs :guard (obs-span-forest-p forest) :verify-guards t))
  (if (atom forest)
      t
    (and (null (obs-find-span (obs-span-id (car forest)) (cdr forest)))
         (obs-span-ids-unique-p (cdr forest)))))

(defun obs-open-root-span (forest span-id trace-hi trace-lo)
  "Open a new root span (`parent-id = 0`, `depth = 0`) with fresh `span-id` and
   non-zero 128-bit W3C trace ID. Returns `(:ok next-forest)` or `(:err reason)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (obs-span-forest-p forest))
     (list :err :invalid-forest))
    ((not (and (posp span-id) (< span-id (obs-u64-limit))))
     (list :err :invalid-span-id))
    ((not (and (natp trace-hi) (< trace-hi (obs-u64-limit))
               (natp trace-lo) (< trace-lo (obs-u64-limit))
               (or (> trace-hi 0) (> trace-lo 0))))
     (list :err :invalid-trace-id))
    ((obs-find-span span-id forest)
     (list :err :duplicate-span-id))
    (t
     (list :ok (cons (make-obs-span-node span-id 0 trace-hi trace-lo 0) forest)))))

(defun obs-open-child-span (forest span-id parent-id)
  "Open a child span under existing `parent-id` with fresh distinct `span-id`,
   inheriting parent's exact `(trace-hi trace-lo)` and `depth = parent.depth + 1`.
   Returns `(:ok next-forest)` or `(:err reason)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (obs-span-forest-p forest))
     (list :err :invalid-forest))
    ((not (and (posp span-id) (< span-id (obs-u64-limit))))
     (list :err :invalid-span-id))
    ((not (and (posp parent-id) (< parent-id (obs-u64-limit))))
     (list :err :invalid-parent-id))
    ((equal span-id parent-id)
     (list :err :self-parent))
    ((obs-find-span span-id forest)
     (list :err :duplicate-span-id))
    (t
     (let ((parent (obs-find-span parent-id forest)))
       (if (null parent)
           (list :err :missing-parent)
         (list :ok (cons (make-obs-span-node
                          span-id
                          parent-id
                          (obs-span-trace-hi parent)
                          (obs-span-trace-lo parent)
                          (+ (obs-span-depth parent) 1))
                         forest)))))))

(defun obs-node-acyclic-link-p (node forest)
  "Root (`parent-id = 0`) has `depth = 0`; child (`parent-id > 0`) points to an
   existing parent in `forest` with distinct `span-id` and strictly smaller `depth`."
  (declare (xargs :guard (and (obs-span-node-p node) (obs-span-forest-p forest))
                  :verify-guards t))
  (let ((pid (obs-span-parent-id node)))
    (if (equal pid 0)
        (equal (obs-span-depth node) 0)
      (let ((parent (obs-find-span pid forest)))
        (and (not (null parent))
             (not (equal (obs-span-id node) pid))
             (< (obs-span-depth parent) (obs-span-depth node)))))))

(defun obs-all-nodes-acyclic-p (nodes forest)
  (declare (xargs :guard (and (obs-span-forest-p nodes) (obs-span-forest-p forest))
                  :verify-guards t))
  (if (atom nodes)
      t
    (and (obs-node-acyclic-link-p (car nodes) forest)
         (obs-all-nodes-acyclic-p (cdr nodes) forest))))

(defun obs-span-forest-acyclic-p (forest)
  "Strict parent-depth-decreasing forest invariant ensuring zero cycles."
  (declare (xargs :guard t :verify-guards t))
  (and (obs-span-forest-p forest)
       (obs-span-ids-unique-p forest)
       (obs-all-nodes-acyclic-p forest forest)))

(defun obs-node-trace-conserved-p (node forest)
  "Every child preserves its parent's exact `(trace-hi trace-lo)` and points to an
   existing ancestor with strictly smaller `depth` and distinct `span-id`."
  (declare (xargs :guard (and (obs-span-node-p node) (obs-span-forest-p forest))
                  :verify-guards t))
  (let ((pid (obs-span-parent-id node)))
    (if (equal pid 0)
        (equal (obs-span-depth node) 0)
      (let ((parent (obs-find-span pid forest)))
        (and (not (null parent))
             (not (equal (obs-span-id node) pid))
             (< (obs-span-depth parent) (obs-span-depth node))
             (equal (obs-span-trace-hi node) (obs-span-trace-hi parent))
             (equal (obs-span-trace-lo node) (obs-span-trace-lo parent)))))))

(defun obs-all-nodes-trace-conserved-p (nodes forest)
  (declare (xargs :guard (and (obs-span-forest-p nodes) (obs-span-forest-p forest))
                  :verify-guards t))
  (if (atom nodes)
      t
    (and (obs-node-trace-conserved-p (car nodes) forest)
         (obs-all-nodes-trace-conserved-p (cdr nodes) forest))))

(defun obs-trace-conserved-p (forest)
  "Cross-FFI trace conservation invariant over the entire span forest."
  (declare (xargs :guard t :verify-guards t))
  (and (obs-span-forest-p forest)
       (obs-span-ids-unique-p forest)
       (obs-all-nodes-trace-conserved-p forest forest)))

(defun obs-child-trace-pair-valid-p (parent-hi parent-lo parent-sid
                                     child-hi child-lo child-sid)
  "O(1) cross-FFI check that a child span preserved its parent's non-zero 128-bit
   `(trace-hi trace-lo)` and received a distinct positive 64-bit `span-id`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp parent-hi) (< parent-hi (obs-u64-limit))
       (natp parent-lo) (< parent-lo (obs-u64-limit))
       (or (> parent-hi 0) (> parent-lo 0))
       (posp parent-sid) (< parent-sid (obs-u64-limit))
       (equal child-hi parent-hi)
       (equal child-lo parent-lo)
       (posp child-sid) (< child-sid (obs-u64-limit))
       (not (equal child-sid parent-sid))))

;;; 3. Sensitive-Field Redaction & Non-Leakage --------------------------------

(defun obs-substr-ci-at-p (hay needle idx pos nlen)
  (declare (xargs :guard (and (stringp hay) (stringp needle)
                              (natp idx) (natp pos) (natp nlen)
                              (<= pos nlen)
                              (equal nlen (length needle))
                              (<= (+ idx nlen) (length hay)))
                  :measure (nfix (- (nfix nlen) (nfix pos)))
                  :verify-guards t))
  (if (mbt (and (stringp hay) (stringp needle)
                (natp idx) (natp pos) (natp nlen)
                (<= pos nlen)
                (equal nlen (length needle))
                (<= (+ idx nlen) (length hay))))
      (if (>= pos nlen)
          t
        (if (equal (tf-ascii-downcase-code (char-code (char hay (+ idx pos))))
                   (tf-ascii-downcase-code (char-code (char needle pos))))
            (obs-substr-ci-at-p hay needle idx (+ pos 1) nlen)
          nil))
    nil))

(defun obs-substr-ci-scan (hay needle idx limit nlen)
  (declare (xargs :guard (and (stringp hay) (stringp needle)
                              (natp idx) (natp limit) (natp nlen)
                              (equal nlen (length needle))
                              (<= (+ limit nlen) (length hay)))
                  :measure (nfix (+ 1 (- (nfix limit) (nfix idx))))
                  :verify-guards t))
  (if (mbt (and (stringp hay) (stringp needle)
                (natp idx) (natp limit) (natp nlen)
                (equal nlen (length needle))
                (<= (+ limit nlen) (length hay))))
      (if (> idx limit)
          nil
        (if (obs-substr-ci-at-p hay needle idx 0 nlen)
            t
          (obs-substr-ci-scan hay needle (+ idx 1) limit nlen)))
    nil))

(defun obs-contains-ci-p (hay needle)
  (declare (xargs :guard (and (stringp hay) (stringp needle)) :verify-guards t))
  (let ((hlen (length hay))
        (nlen (length needle)))
    (cond
      ((equal nlen 0) t)
      ((< hlen nlen) nil)
      (t (obs-substr-ci-scan hay needle 0 (- hlen nlen) nlen)))))

(defun obs-equal-ci-p (a b)
  "ASCII case-insensitive exact string equality."
  (declare (xargs :guard (and (stringp a) (stringp b)) :verify-guards t))
  (let ((alen (length a))
        (blen (length b)))
    (if (equal alen blen)
        (obs-substr-ci-at-p a b 0 0 blen)
      nil)))

(defun obs-sensitive-key-stems ()
  "Canonical 21 lowercase substring stems for sensitive/PII/credential/SQL-parameter keys."
  (declare (xargs :guard t :verify-guards t))
  '("password"
    "passwd"
    "token"
    "secret"
    "cookie"
    "set-cookie"
    "authorization"
    "csrf"
    "mfa"
    "totp"
    "sql_param"
    "bind_param"
    "pii"
    "email"
    "ssn"
    "credit_card"
    "session_id_raw"
    "api_key"
    "apikey"
    "credential"
    "private_key"))

(defun obs-any-stem-ci-p (key stems)
  (declare (xargs :guard (and (stringp key) (string-listp stems)) :verify-guards t))
  (cond
    ((atom stems) nil)
    ((obs-contains-ci-p key (car stems)) t)
    (t (obs-any-stem-ci-p key (cdr stems)))))

(defun obs-sensitive-key-p (key)
  "Case-insensitive predicate identifying sensitive/PII/credential/SQL-bind field keys."
  (declare (xargs :guard t :verify-guards t))
  (if (stringp key)
      (or (obs-any-stem-ci-p key (obs-sensitive-key-stems))
          (obs-equal-ci-p key "param"))
    nil))

(defun obs-redacted-placeholder ()
  "Canonical placeholder replacing sensitive field values."
  (declare (xargs :guard t :verify-guards t))
  "[REDACTED]")

(defun obs-kv-p (kv)
  "String key-value pair `(key . value)`."
  (declare (xargs :guard t :verify-guards t))
  (and (consp kv)
       (stringp (car kv))
       (stringp (cdr kv))))

(defun obs-kv-list-p (fields)
  "Proper list of `(key . value)` string pairs."
  (declare (xargs :guard t :verify-guards t))
  (if (atom fields)
      (null fields)
    (and (obs-kv-p (car fields))
         (obs-kv-list-p (cdr fields)))))

(defun obs-redact-kv (kv)
  "Replace value with `\"[REDACTED]\"` iff `(car kv)` matches `obs-sensitive-key-p`."
  (declare (xargs :guard t :verify-guards t))
  (if (obs-kv-p kv)
      (if (obs-sensitive-key-p (car kv))
          (cons (car kv) (obs-redacted-placeholder))
        kv)
    nil))

(defun obs-redact-fields (fields)
  "Redact every sensitive `(key . value)` pair in `fields`, dropping malformed entries."
  (declare (xargs :guard t :verify-guards t))
  (if (atom fields)
      nil
    (if (obs-kv-p (car fields))
        (cons (obs-redact-kv (car fields))
              (obs-redact-fields (cdr fields)))
      (obs-redact-fields (cdr fields)))))

(defun obs-record-safe-p (fields)
  "Holds iff `fields` is a proper KV list and NO sensitive key retains an
   unredacted value (every retained sensitive key equals `\"[REDACTED]\"`)."
  (declare (xargs :guard t :verify-guards t))
  (if (atom fields)
      (null fields)
    (and (obs-kv-p (car fields))
         (or (not (obs-sensitive-key-p (caar fields)))
             (equal (cdar fields) (obs-redacted-placeholder)))
         (obs-record-safe-p (cdr fields)))))

;;; 4. Severity Preservation & Protected ERROR/WARN Two-Lane Ring -------------

(defun obs-ring-entry-p (entry)
  "3-tuple `(seq level payload)` retained in the two-lane diagnostic ring."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp entry)
       (equal (len entry) 3)
       (natp (nth 0 entry))
       (obs-level-p (nth 1 entry))
       (stringp (nth 2 entry))))

(defun make-obs-ring-entry (seq level payload)
  (declare (xargs :guard (and (natp seq) (obs-level-p level) (stringp payload))
                  :verify-guards t))
  (list seq level payload))

(defun obs-ring-entry-seq (entry)
  (declare (xargs :guard (obs-ring-entry-p entry) :verify-guards t))
  (nth 0 entry))

(defun obs-ring-entry-level (entry)
  (declare (xargs :guard (obs-ring-entry-p entry) :verify-guards t))
  (nth 1 entry))

(defun obs-ring-entry-payload (entry)
  (declare (xargs :guard (obs-ring-entry-p entry) :verify-guards t))
  (nth 2 entry))

(defun obs-protected-lane-p (lane)
  "Proper list of `:warn`/`:error` entries."
  (declare (xargs :guard t :verify-guards t))
  (if (atom lane)
      (null lane)
    (and (obs-ring-entry-p (car lane))
         (obs-protected-severity-p (obs-ring-entry-level (car lane)))
         (obs-protected-lane-p (cdr lane)))))

(defun obs-low-lane-p (lane)
  "Proper list of `:trace`/`:debug`/`:info` entries."
  (declare (xargs :guard t :verify-guards t))
  (if (atom lane)
      (null lane)
    (and (obs-ring-entry-p (car lane))
         (not (obs-protected-severity-p (obs-ring-entry-level (car lane))))
         (obs-low-lane-p (cdr lane)))))

(local
 (defthm obs-true-listp-when-protected-lane
   (implies (obs-protected-lane-p lane)
            (true-listp lane))))

(local
 (defthm obs-true-listp-when-low-lane
   (implies (obs-low-lane-p lane)
            (true-listp lane))))

(defun obs-take-first (n xs)
  "Retain at most the newest `n` entries from list `xs`."
  (declare (xargs :guard (and (natp n) (true-listp xs))
                  :measure (nfix n)
                  :verify-guards t))
  (if (or (not (posp n)) (atom xs))
      nil
    (cons (car xs) (obs-take-first (- n 1) (cdr xs)))))

(defun obs-ring-p (ring)
  "Bounded two-lane ring `(protected-lane low-lane protected-cap low-cap)`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp ring)
       (equal (len ring) 4)
       (obs-protected-lane-p (nth 0 ring))
       (obs-low-lane-p (nth 1 ring))
       (posp (nth 2 ring))
       (posp (nth 3 ring))
       (<= (len (nth 0 ring)) (nth 2 ring))
       (<= (len (nth 1 ring)) (nth 3 ring))))

(defun make-obs-ring (protected-cap low-cap)
  "Construct an empty bounded two-lane diagnostic ring."
  (declare (xargs :guard (and (posp protected-cap) (posp low-cap))
                  :verify-guards t))
  (list nil nil protected-cap low-cap))

(defun obs-ring-protected-lane (ring)
  (declare (xargs :guard (obs-ring-p ring) :verify-guards t))
  (nth 0 ring))

(defun obs-ring-low-lane (ring)
  (declare (xargs :guard (obs-ring-p ring) :verify-guards t))
  (nth 1 ring))

(defun obs-ring-protected-cap (ring)
  (declare (xargs :guard (obs-ring-p ring) :verify-guards t))
  (nth 2 ring))

(defun obs-ring-low-cap (ring)
  (declare (xargs :guard (obs-ring-p ring) :verify-guards t))
  (nth 3 ring))

(defun obs-ring-push-protected (ring entry)
  "Push `entry` into bounded two-lane ring `(protected-lane low-lane protected-cap low-cap)`.
   - `:warn` / `:error` records enter `protected-lane` with severity preserved verbatim.
   - `:trace` / `:debug` / `:info` records enter `low-lane` and NEVER alter `protected-lane`."
  (declare (xargs :guard t :verify-guards t))
  (if (not (and (obs-ring-p ring) (obs-ring-entry-p entry)))
      ring
    (let ((prot-lane (obs-ring-protected-lane ring))
          (low-lane  (obs-ring-low-lane ring))
          (prot-cap  (obs-ring-protected-cap ring))
          (low-cap   (obs-ring-low-cap ring)))
      (if (obs-protected-severity-p (obs-ring-entry-level entry))
          (list (obs-take-first prot-cap (cons entry prot-lane))
                low-lane
                prot-cap
                low-cap)
        (list prot-lane
              (obs-take-first low-cap (cons entry low-lane))
              prot-cap
              low-cap)))))

;;; 5. Ordered OTel Shutdown Conservation -------------------------------------

(defun obs-shutdown-order-valid-p (order)
  "Verify exact deterministic OTel shutdown sequence: strictly `(:logs :traces :metrics)`."
  (declare (xargs :guard t :verify-guards t))
  (if (equal order '(:logs :traces :metrics))
      t
    nil))

(defun obs-drain-conserved-p (enqueued exported discarded)
  "Verify exact batch drain accounting: `(+ exported discarded) == enqueued`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp enqueued)
       (natp exported)
       (natp discarded)
       (equal (+ exported discarded) enqueued)))

(defun obs-drain-finalize (enqueued exported)
  "Compute final `(enqueued exported discarded)` accounting on shutdown drain."
  (declare (xargs :guard t :verify-guards t))
  (if (and (natp enqueued) (natp exported) (<= exported enqueued))
      (list :ok (list enqueued exported (- enqueued exported)))
    (list :err :invalid-drain-counts)))

;;; 6. InFlightOp / TrackedTask Conservation & Per-Execution Trace Isolation --

(defun obs-task-state-p (st)
  "All 6 explicit states of an `InFlightOp` / `TrackedTask` lifecycle."
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal st '(:pending-worker
                         :running
                         :awaiting-cl-reverse
                         :completed-unclaimed
                         :cancelling
                         :retired))
      t
    nil))

(defun obs-task-event-p (ev)
  "All 7 explicit transition events on `InFlightOp` / `TrackedTask`."
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal ev '(:worker-start
                         :await-cl-reverse
                         :cl-reverse-resume
                         :complete
                         :claim
                         :cancel
                         :cancel-drain))
      t
    nil))

(defun obs-task-step (st event)
  "Enforce strictly valid `InFlightOp` / `TrackedTask` lifecycle transitions:
   `:pending-worker -> :running -> [:awaiting-cl-reverse -> :running]* -> :completed-unclaimed -> :retired`,
   plus cooperative cancel `:pending-worker|:running|:awaiting-cl-reverse -> :cancelling -> :retired`.
   Returns `(:ok next-state)` or `(:err reason)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((eq st :pending-worker)
     (cond ((eq event :worker-start) (list :ok :running))
           ((eq event :cancel)       (list :ok :cancelling))
           (t                        (list :err :invalid-transition))))
    ((eq st :running)
     (cond ((eq event :await-cl-reverse) (list :ok :awaiting-cl-reverse))
           ((eq event :complete)         (list :ok :completed-unclaimed))
           ((eq event :cancel)           (list :ok :cancelling))
           (t                            (list :err :invalid-transition))))
    ((eq st :awaiting-cl-reverse)
     (cond ((eq event :cl-reverse-resume) (list :ok :running))
           ((eq event :cancel)            (list :ok :cancelling))
           (t                             (list :err :invalid-transition))))
    ((eq st :completed-unclaimed)
     (cond ((eq event :claim) (list :ok :retired))
           (t                 (list :err :invalid-transition))))
    ((eq st :cancelling)
     (cond ((eq event :cancel-drain) (list :ok :retired))
           (t                        (list :err :invalid-transition))))
    ((eq st :retired)
     (list :err :already-retired))
    (t
     (list :err :invalid-state))))

(defun obs-task-active-p (st)
  "True iff `st` is a valid non-retired `InFlightOp` / `TrackedTask` state."
  (declare (xargs :guard t :verify-guards t))
  (and (obs-task-state-p st)
       (not (eq st :retired))))

(defun obs-task-state-list-p (tasks)
  "Proper list of valid `obs-task-state-p` values."
  (declare (xargs :guard t :verify-guards t))
  (if (atom tasks)
      (null tasks)
    (and (obs-task-state-p (car tasks))
         (obs-task-state-list-p (cdr tasks)))))

(defun obs-task-active-count (tasks)
  "Count non-retired active tasks in `tasks`."
  (declare (xargs :guard (obs-task-state-list-p tasks) :verify-guards t))
  (if (atom tasks)
      0
    (+ (if (obs-task-active-p (car tasks)) 1 0)
       (obs-task-active-count (cdr tasks)))))

(defun obs-tasks-can-seal-p (tasks)
  "True iff `tasks` is a valid task-state list and EVERY task is `:retired`
   (zero active tasks before `PreparedMemory::seal()`)."
  (declare (xargs :guard t :verify-guards t))
  (if (atom tasks)
      (null tasks)
    (and (eq (car tasks) :retired)
         (obs-tasks-can-seal-p (cdr tasks)))))

(defun obs-trace-quad-p (q)
  "4-tuple `(trace-hi trace-lo span-id parent-span-id)` of unsigned 64-bit W3C IDs."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp q)
       (equal (len q) 4)
       (natp (nth 0 q)) (< (nth 0 q) (obs-u64-limit))
       (natp (nth 1 q)) (< (nth 1 q) (obs-u64-limit))
       (natp (nth 2 q)) (< (nth 2 q) (obs-u64-limit))
       (natp (nth 3 q)) (< (nth 3 q) (obs-u64-limit))))

(defun make-obs-trace-quad (hi lo sid parent-sid)
  "Construct a validated 4-tuple W3C trace quad."
  (declare (xargs :guard (and (natp hi) (< hi (obs-u64-limit))
                              (natp lo) (< lo (obs-u64-limit))
                              (natp sid) (< sid (obs-u64-limit))
                              (natp parent-sid) (< parent-sid (obs-u64-limit)))
                  :verify-guards t))
  (list hi lo sid parent-sid))

(defun obs-exec-trace-map-p (trace-map)
  "Pure per-execution association list mapping `exec-id` (`posp`) -> `obs-trace-quad-p`."
  (declare (xargs :guard t :verify-guards t))
  (if (atom trace-map)
      (null trace-map)
    (and (consp (car trace-map))
         (posp (caar trace-map))
         (obs-trace-quad-p (cdar trace-map))
         (obs-exec-trace-map-p (cdr trace-map)))))

(defun obs-exec-get-trace (exec-id trace-map)
  "Read `exec-id`'s isolated W3C trace quad from `trace-map`, or `(0 0 0 0)` if unbound."
  (declare (xargs :guard (and (posp exec-id) (obs-exec-trace-map-p trace-map))
                  :verify-guards t))
  (cond
    ((atom trace-map) (list 0 0 0 0))
    ((equal (caar trace-map) exec-id) (cdar trace-map))
    (t (obs-exec-get-trace exec-id (cdr trace-map)))))

(defun obs-exec-set-trace (exec-id quad trace-map)
  "Set ONLY `exec-id`'s trace quad in `trace-map` (zero ambient global state)."
  (declare (xargs :guard (and (posp exec-id)
                              (obs-trace-quad-p quad)
                              (obs-exec-trace-map-p trace-map))
                  :verify-guards t))
  (cond
    ((atom trace-map) (list (cons exec-id quad)))
    ((equal (caar trace-map) exec-id)
     (cons (cons exec-id quad) (cdr trace-map)))
    (t (cons (car trace-map)
             (obs-exec-set-trace exec-id quad (cdr trace-map))))))

(local
 (defthm obs-exec-trace-map-p-of-set-trace
   (implies (and (posp exec-id)
                 (obs-trace-quad-p quad)
                 (obs-exec-trace-map-p trace-map))
            (obs-exec-trace-map-p (obs-exec-set-trace exec-id quad trace-map)))))

(defun obs-trace-isolated-p (exec-a exec-b new-quad-a trace-map)
  "Verify per-execution trace isolation: updating `exec-a` to `new-quad-a` updates
   `exec-a` while leaving distinct `exec-b`'s trace quad byte-for-byte unchanged."
  (declare (xargs :guard t :verify-guards t))
  (if (and (posp exec-a)
           (posp exec-b)
           (not (equal exec-a exec-b))
           (obs-trace-quad-p new-quad-a)
           (obs-exec-trace-map-p trace-map))
      (let ((before-b (obs-exec-get-trace exec-b trace-map))
            (updated  (obs-exec-set-trace exec-a new-quad-a trace-map)))
        (and (equal (obs-exec-get-trace exec-a updated) new-quad-a)
             (equal (obs-exec-get-trace exec-b updated) before-b)))
    nil))
