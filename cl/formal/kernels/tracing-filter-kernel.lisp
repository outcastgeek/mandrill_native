;;;; cl/formal/kernels/tracing-filter-kernel.lisp
;;;;
;;;; Domain 13: Guard-verified pure ANSI-CL per-crate tracing filter directive
;;;; parser, exact `::` module-boundary longest-prefix matcher, level
;;;; monotonicity evaluator, and atomic reload kernel.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; executed natively in SBCL by `cl/effect_otel`, `def-app`, and `mer-cli`
;;;; (exact 1:1 twin of Rust `mandrill_otel_configure_tracing`).

(in-package "MANDRILL-FORMAL-KERNELS")

(local
 (defthm tf-characterp-of-char
   (implies (and (stringp s) (natp i) (< i (length s)))
            (characterp (char s i)))))

(local (in-theory (disable char)))

;;; 1. ASCII Character, Trim, & Case-Insensitive Comparison Helpers -----------

(defun tf-ascii-ws-code-p (code)
  "ASCII whitespace: space (32), tab (9), LF (10), CR (13)."
  (declare (xargs :guard (natp code) :verify-guards t))
  (if (or (equal code 32)
          (equal code 9)
          (equal code 10)
          (equal code 13))
      t
    nil))

(defun tf-ascii-downcase-code (code)
  (declare (xargs :guard (natp code) :verify-guards t))
  (if (and (>= code 65) (<= code 90))
      (+ code 32)
    code))

(defun tf-trim-left-idx (s idx len)
  (declare (xargs :guard (and (stringp s)
                              (natp idx)
                              (natp len)
                              (<= idx len)
                              (<= len (length s)))
                  :measure (nfix (- (nfix len) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (natp len) (< idx len) (<= len (length s))))
      (nfix idx)
    (if (tf-ascii-ws-code-p (char-code (char s idx)))
        (tf-trim-left-idx s (+ idx 1) len)
      idx)))

(local
 (defthm tf-trim-left-idx-natp
   (implies (and (stringp s) (natp idx) (natp len) (<= idx len) (<= len (length s)))
            (natp (tf-trim-left-idx s idx len)))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm tf-trim-left-idx-lower
   (implies (and (stringp s) (natp idx) (natp len) (<= idx len) (<= len (length s)))
            (<= idx (tf-trim-left-idx s idx len)))
   :rule-classes (:rewrite :linear)))

(local
 (defthm tf-trim-left-idx-upper
   (implies (and (stringp s) (natp idx) (natp len) (<= idx len) (<= len (length s)))
            (<= (tf-trim-left-idx s idx len) len))
   :rule-classes (:rewrite :linear)))

(defun tf-trim-right-idx (s start end)
  (declare (xargs :guard (and (stringp s)
                              (natp start)
                              (natp end)
                              (<= start end)
                              (<= end (length s)))
                  :measure (nfix (- (nfix end) (nfix start)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp start) (natp end) (< start end) (<= end (length s))))
      (nfix end)
    (if (tf-ascii-ws-code-p (char-code (char s (- end 1))))
        (tf-trim-right-idx s start (- end 1))
      end)))

(local
 (defthm tf-trim-right-idx-natp
   (implies (and (stringp s) (natp start) (natp end) (<= start end) (<= end (length s)))
            (natp (tf-trim-right-idx s start end)))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm tf-trim-right-idx-lower
   (implies (and (stringp s) (natp start) (natp end) (<= start end) (<= end (length s)))
            (<= start (tf-trim-right-idx s start end)))
   :rule-classes (:rewrite :linear)))

(local
 (defthm tf-trim-right-idx-upper
   (implies (and (stringp s) (natp start) (natp end) (<= start end) (<= end (length s)))
            (<= (tf-trim-right-idx s start end) end))
   :rule-classes (:rewrite :linear)))

(defun tf-trim-string (s)
  (declare (xargs :guard (stringp s) :verify-guards t))
  (let* ((len (length s))
         (lo  (tf-trim-left-idx s 0 len))
         (hi  (tf-trim-right-idx s lo len)))
    (subseq s lo hi)))

(local
 (defthm tf-stringp-of-subseq
   (implies (and (stringp s) (natp lo) (natp hi) (<= lo hi) (<= hi (length s)))
            (stringp (subseq s lo hi)))))

(local
 (defthm tf-stringp-of-trim-string
   (implies (stringp s)
            (stringp (tf-trim-string s)))
   :rule-classes (:rewrite :type-prescription)))

(local (in-theory (disable tf-trim-string)))

(defun tf-string-equal-ci-at (a b idx len)
  (declare (xargs :guard (and (stringp a)
                              (stringp b)
                              (natp idx)
                              (natp len)
                              (<= idx len)
                              (<= len (length a))
                              (<= len (length b)))
                  :measure (nfix (- (nfix len) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp a) (stringp b) (natp idx) (natp len)
                (< idx len) (<= len (length a)) (<= len (length b))))
      t
    (and (equal (tf-ascii-downcase-code (char-code (char a idx)))
                (tf-ascii-downcase-code (char-code (char b idx))))
         (tf-string-equal-ci-at a b (+ idx 1) len))))

(defun tf-string-equal-ci-p (a b)
  (declare (xargs :guard (and (stringp a) (stringp b)) :verify-guards t))
  (and (equal (length a) (length b))
       (tf-string-equal-ci-at a b 0 (length a))))

(defun tf-find-char (s ch idx len)
  (declare (xargs :guard (and (stringp s)
                              (characterp ch)
                              (natp idx)
                              (natp len)
                              (<= idx len)
                              (<= len (length s)))
                  :measure (nfix (- (nfix len) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (natp len) (< idx len) (<= len (length s))))
      (nfix len)
    (if (equal (char s idx) ch)
        idx
      (tf-find-char s ch (+ idx 1) len))))

(local
 (defthm tf-find-char-natp
   (implies (and (stringp s) (natp idx) (natp len) (<= idx len) (<= len (length s)))
            (natp (tf-find-char s ch idx len)))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm tf-find-char-lower
   (implies (and (stringp s) (natp idx) (natp len) (<= idx len) (<= len (length s)))
            (<= idx (tf-find-char s ch idx len)))
   :rule-classes (:rewrite :linear)))

(local
 (defthm tf-find-char-upper
   (implies (and (stringp s) (natp idx) (natp len) (<= idx len) (<= len (length s)))
            (<= (tf-find-char s ch idx len) len))
   :rule-classes (:rewrite :linear)))

;;; 2. Tracing Levels & Ordering ----------------------------------------------

(defun tf-level-p (lvl)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal lvl '(:off :error :warn :info :debug :trace)) t nil))

(defun tf-event-level-p (lvl)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal lvl '(:error :warn :info :debug :trace)) t nil))

(defun tf-level-rank (lvl)
  (declare (xargs :guard (tf-level-p lvl) :verify-guards t))
  (cond
    ((eq lvl :off)   0)
    ((eq lvl :error) 1)
    ((eq lvl :warn)  2)
    ((eq lvl :info)  3)
    ((eq lvl :debug) 4)
    ((eq lvl :trace) 5)
    (t               0)))

(defun parse-tracing-level-token (raw)
  "Case-insensitive tracing level parser:
`off`/`none` -> `:off`, `error` -> `:error`, `warn`/`warning` -> `:warn`,
`info` -> `:info`, `debug` -> `:debug`, `trace` -> `:trace`; else `:invalid`."
  (declare (xargs :guard t :verify-guards t))
  (if (not (stringp raw))
      :invalid
    (let ((tok (tf-trim-string raw)))
      (cond
        ((or (tf-string-equal-ci-p tok "off")
             (tf-string-equal-ci-p tok "none"))
         :off)
        ((tf-string-equal-ci-p tok "error")
         :error)
        ((or (tf-string-equal-ci-p tok "warn")
             (tf-string-equal-ci-p tok "warning"))
         :warn)
        ((tf-string-equal-ci-p tok "info")
         :info)
        ((tf-string-equal-ci-p tok "debug")
         :debug)
        ((tf-string-equal-ci-p tok "trace")
         :trace)
        (t :invalid)))))

(local
 (defthm tf-level-p-of-parse-tracing-level-token
   (implies (not (eq (parse-tracing-level-token raw) :invalid))
            (tf-level-p (parse-tracing-level-token raw)))))

(local (in-theory (disable parse-tracing-level-token tf-level-p tf-event-level-p)))

;;; 3. Exact `::` Module-Path Target Validation & Prefix Matching -------------

(defun tf-ident-char-code-p (code)
  "Valid Rust/crate target identifier byte: `[A-Za-z0-9_-]`."
  (declare (xargs :guard (natp code) :verify-guards t))
  (if (or (and (>= code 65) (<= code 90))   ; A-Z
          (and (>= code 97) (<= code 122))  ; a-z
          (and (>= code 48) (<= code 57))   ; 0-9
          (equal code 95)                   ; _
          (equal code 45))                  ; -
      t
    nil))

(defun tf-valid-target-scan (s idx len expect-ident-p)
  "Validate non-empty identifier segments separated strictly by `::`.
Rejects empty string, leading/trailing `::`, empty segments (`a::::b`), and single `:`."
  (declare (xargs :guard (and (stringp s)
                              (natp idx)
                              (natp len)
                              (<= idx len)
                              (<= len (length s))
                              (booleanp expect-ident-p))
                  :measure (nfix (- (nfix len) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (natp len) (<= idx len) (<= len (length s))))
      nil
    (if (equal idx len)
        (not expect-ident-p)
      (let ((code (char-code (char s idx))))
        (cond
          ((tf-ident-char-code-p code)
           (tf-valid-target-scan s (+ idx 1) len nil))
          ((and (not expect-ident-p)
                (equal code 58)
                (< (+ idx 1) len)
                (equal (char-code (char s (+ idx 1))) 58))
           (tf-valid-target-scan s (+ idx 2) len t))
          (t nil))))))

(defun valid-tracing-target-p (s)
  (declare (xargs :guard t :verify-guards t))
  (and (stringp s)
       (> (length s) 0)
       (tf-valid-target-scan s 0 (length s) t)))

(local
 (defthm stringp-when-valid-tracing-target-p
   (implies (valid-tracing-target-p s)
            (stringp s))
   :rule-classes (:rewrite :forward-chaining)))

(local (in-theory (disable valid-tracing-target-p)))

(defun tf-rule-p (r)
  (declare (xargs :guard t :verify-guards t))
  (and (consp r)
       (valid-tracing-target-p (car r))
       (tf-level-p (cdr r))))

(defun tf-rules-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (tf-rule-p (car xs))
         (tf-rules-p (cdr xs)))))

(defun tf-filter-state-p (st)
  (declare (xargs :guard t :verify-guards t))
  (and (consp st)
       (tf-level-p (car st))
       (tf-rules-p (cdr st))))

(defun tf-assoc-has-key-p (k rules)
  (declare (xargs :guard (and (stringp k) (tf-rules-p rules)) :verify-guards t))
  (cond
    ((atom rules) nil)
    ((equal (caar rules) k) t)
    (t (tf-assoc-has-key-p k (cdr rules)))))

(defun normalize-filter-rules (rules)
  "Normalize directive rule list by deduplicating identical target keys (last directive wins)."
  (declare (xargs :guard (tf-rules-p rules) :verify-guards t))
  (cond
    ((atom rules) nil)
    ((tf-assoc-has-key-p (caar rules) (cdr rules))
     (normalize-filter-rules (cdr rules)))
    (t
     (cons (car rules) (normalize-filter-rules (cdr rules))))))

(local
 (defthm tf-rules-p-of-normalize-filter-rules
   (implies (tf-rules-p rules)
            (tf-rules-p (normalize-filter-rules rules)))))

(local
 (defthm tf-rules-p-of-revappend
   (implies (and (tf-rules-p a) (tf-rules-p b))
            (tf-rules-p (revappend a b)))))

;;; 4. Total Directive Parser -------------------------------------------------

(defun tf-parse-directives-loop (s idx len default-lvl rev-rules)
  (declare (xargs :guard (and (stringp s)
                              (natp idx)
                              (natp len)
                              (<= idx len)
                              (<= len (length s))
                              (tf-level-p default-lvl)
                              (tf-rules-p rev-rules))
                  :measure (nfix (- (nfix len) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (natp len) (< idx len) (<= len (length s))))
      (list :ok (cons default-lvl (normalize-filter-rules (revappend rev-rules nil))))
    (let* ((end      (tf-find-char s #\, idx len))
           (next-idx (if (< end len) (+ end 1) len))
           (item     (tf-trim-string (subseq s idx end)))
           (ilen     (length item)))
      (if (equal ilen 0)
          (tf-parse-directives-loop s next-idx len default-lvl rev-rules)
        (let ((eq-pos (tf-find-char item #\= 0 ilen)))
          (if (< eq-pos ilen)
              (let ((raw-target (tf-trim-string (subseq item 0 eq-pos)))
                    (raw-level  (tf-trim-string (subseq item (+ eq-pos 1) ilen))))
                (cond
                  ((equal (length raw-target) 0)
                   (list :err :empty-target))
                  ((not (valid-tracing-target-p raw-target))
                   (list :err :invalid-target))
                  (t
                   (let ((lvl (parse-tracing-level-token raw-level)))
                     (if (eq lvl :invalid)
                         (list :err :invalid-level)
                       (tf-parse-directives-loop
                        s next-idx len default-lvl
                        (cons (cons raw-target lvl) rev-rules)))))))
            (let ((lvl (parse-tracing-level-token item)))
              (if (eq lvl :invalid)
                  (list :err :invalid-level)
                (tf-parse-directives-loop s next-idx len lvl rev-rules)))))))))

(defun parse-tracing-directives (raw-str)
  "Parse comma-separated `RUST_LOG`-style per-crate tracing directives into
`(:ok (default-level . rules))` or `(:err reason)`.
Empty/whitespace input parses to `(:ok (:off . nil))`.
Rejects empty targets (`=info`), empty module segments (`a::::b=info`, `::a=info`,
`a::=info`), single-colon targets (`a:b=info`), and unknown levels."
  (declare (xargs :guard t :verify-guards t))
  (if (not (stringp raw-str))
      (list :err :invalid-input)
    (let ((trimmed (tf-trim-string raw-str)))
      (if (equal (length trimmed) 0)
          (list :ok (cons :off nil))
        (tf-parse-directives-loop trimmed 0 (length trimmed) :off nil)))))

;;; 5. Exact `::` Longest-Prefix Specificity Matcher & Atomic Reload ----------

(defun tf-prefix-chars-match-p (s prefix idx plen)
  (declare (xargs :guard (and (stringp s)
                              (stringp prefix)
                              (natp idx)
                              (natp plen)
                              (<= idx plen)
                              (<= plen (length prefix))
                              (<= plen (length s)))
                  :measure (nfix (- (nfix plen) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (stringp prefix) (natp idx) (natp plen)
                (< idx plen) (<= plen (length prefix)) (<= plen (length s))))
      t
    (and (equal (char s idx) (char prefix idx))
         (tf-prefix-chars-match-p s prefix (+ idx 1) plen))))

(defun tracing-target-matches-prefix-p (target prefix)
  "Exact `::` module-boundary matching: `target` equals `prefix`, OR `target`
starts with `prefix` immediately followed by `::` (eliminating single-colon
and partial-segment false matches like `a:b` or `a::bc` against `a` / `a::b`)."
  (declare (xargs :guard (and (stringp target) (stringp prefix)) :verify-guards t))
  (if (equal target prefix)
      (> (length prefix) 0)
    (let ((plen (length prefix))
          (tlen (length target)))
      (and (> plen 0)
           (>= tlen (+ plen 2))
           (tf-prefix-chars-match-p target prefix 0 plen)
           (equal (char target plen) #\:)
           (equal (char target (+ plen 1)) #\:)))))

(defun tf-select-longest-rule (rules target has-best-p best-len best-lvl default-lvl)
  (declare (xargs :guard (and (tf-rules-p rules)
                              (stringp target)
                              (booleanp has-best-p)
                              (natp best-len)
                              (tf-level-p best-lvl)
                              (tf-level-p default-lvl))
                  :verify-guards t))
  (if (atom rules)
      (if has-best-p best-lvl default-lvl)
    (let* ((prefix (caar rules))
           (rlvl   (cdar rules))
           (plen   (length prefix)))
      (if (and (tracing-target-matches-prefix-p target prefix)
               (or (not has-best-p) (> plen best-len)))
          (tf-select-longest-rule (cdr rules) target t plen rlvl default-lvl)
        (tf-select-longest-rule (cdr rules) target has-best-p best-len best-lvl default-lvl)))))

(local
 (defthm tf-level-p-when-tf-event-level-p
   (implies (tf-event-level-p lvl)
            (tf-level-p lvl))
   :hints (("Goal" :in-theory (enable tf-event-level-p tf-level-p)))))

(local
 (defthm tf-level-p-of-select-longest-rule
   (implies (and (tf-rules-p rules)
                 (tf-level-p best-lvl)
                 (tf-level-p default-lvl))
            (tf-level-p (tf-select-longest-rule rules target has-best-p best-len best-lvl default-lvl)))))

(defun tf-effective-limit (rules default-level target)
  (declare (xargs :guard (and (tf-rules-p rules)
                              (tf-level-p default-level)
                              (stringp target))
                  :verify-guards t))
  (tf-select-longest-rule rules target nil 0 :off default-level))

(defun filter-allows-p (rules default-level target level)
  "Evaluate whether `(rules, default-level)` permits an event at `(target, level)`.
Uses exact `::` module-boundary longest-prefix specificity; `:off` denies all levels."
  (declare (xargs :guard t :verify-guards t))
  (if (not (and (tf-rules-p rules)
                (tf-level-p default-level)
                (stringp target)
                (tf-event-level-p level)))
      nil
    (let ((limit (tf-effective-limit rules default-level target)))
      (and (not (eq limit :off))
           (<= (tf-level-rank level) (tf-level-rank limit))))))

(defun reload-filter-atomic (active-state raw-str)
  "Atomically parse `raw-str` and replace `active-state` iff parsing succeeds.
Malformed directives return `(list :err active-state)` leaving `active-state`
byte-for-byte unchanged."
  (declare (xargs :guard t :verify-guards t))
  (let ((parsed (parse-tracing-directives raw-str)))
    (if (eq (car parsed) :ok)
        (list :ok (cadr parsed))
      (list :err active-state))))
