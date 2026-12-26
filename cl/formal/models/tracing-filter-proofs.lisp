;;;; cl/formal/models/tracing-filter-proofs.lisp
;;;;
;;;; Domain 13 Inductive Proofs over `cl/formal/kernels/tracing-filter-kernel.lisp`:
;;;; - Total guard-verified case-insensitive level parsing & directive parsing
;;;; - Rejection of empty targets (`=info`), empty module segments (`a::::b=info`,
;;;;   `::a=info`, `a::=info`), single-colon targets (`a:b=info`), and unknown levels
;;;; - Exact `::` module-boundary longest-prefix specificity (`a::b::c` selects
;;;;   `a::b` over `a`; `a::bc` NEVER matches `a::b`; `a:b` NEVER matches `a`)
;;;; - Level monotonicity (`allows(t, lvl1)` & `rank(lvl2) <= rank(lvl1)` => `allows(t, lvl2)`)
;;;; - `:off` dominance (denies ALL levels including `:error`)
;;;; - Atomic reload preservation (malformed directives leave active filter unchanged)
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/tracing-filter-kernel")

;;; Local inductive helper lemmas ---------------------------------------------

(local
 (defthm tf-level-p-of-parse-tracing-level-token-model
   (implies (not (eq (mandrill-formal-kernels::parse-tracing-level-token raw) :invalid))
            (mandrill-formal-kernels::tf-level-p
             (mandrill-formal-kernels::parse-tracing-level-token raw)))))

(local
 (defthm tf-rules-p-of-normalize-model
   (implies (mandrill-formal-kernels::tf-rules-p rules)
            (mandrill-formal-kernels::tf-rules-p
             (mandrill-formal-kernels::normalize-filter-rules rules)))))

(local
 (defthm tf-rules-p-of-revappend-model
   (implies (and (mandrill-formal-kernels::tf-rules-p a)
                 (mandrill-formal-kernels::tf-rules-p b))
            (mandrill-formal-kernels::tf-rules-p (revappend a b)))))

(local
 (defthm tf-no-dup-keys-helper
   (implies (not (mandrill-formal-kernels::tf-assoc-has-key-p k rules))
            (not (mandrill-formal-kernels::tf-assoc-has-key-p
                  k
                  (mandrill-formal-kernels::normalize-filter-rules rules))))))

(defun tf-rules-unique-keys-p (rules)
  (declare (xargs :guard (mandrill-formal-kernels::tf-rules-p rules)))
  (if (atom rules)
      t
    (and (not (mandrill-formal-kernels::tf-assoc-has-key-p (caar rules) (cdr rules)))
         (tf-rules-unique-keys-p (cdr rules)))))

(local
 (defthm tf-rules-unique-keys-p-of-normalize
   (tf-rules-unique-keys-p (mandrill-formal-kernels::normalize-filter-rules rules))))

(local
 (defthm tf-rule-p-of-cons
   (implies (and (mandrill-formal-kernels::valid-tracing-target-p target)
                 (mandrill-formal-kernels::tf-level-p lvl))
            (mandrill-formal-kernels::tf-rule-p (cons target lvl)))))

(local
 (defthm tf-rules-p-of-cons
   (implies (and (mandrill-formal-kernels::tf-rule-p r)
                 (mandrill-formal-kernels::tf-rules-p xs))
            (mandrill-formal-kernels::tf-rules-p (cons r xs)))))

(local
 (defthm tf-parse-directives-loop-ok-well-formed
   (implies (and (mandrill-formal-kernels::tf-level-p default-lvl)
                 (mandrill-formal-kernels::tf-rules-p rev-rules)
                 (equal (car (mandrill-formal-kernels::tf-parse-directives-loop
                              s idx len default-lvl rev-rules))
                        :ok))
            (let ((st (cadr (mandrill-formal-kernels::tf-parse-directives-loop
                             s idx len default-lvl rev-rules))))
              (and (mandrill-formal-kernels::tf-filter-state-p st)
                   (tf-rules-unique-keys-p (cdr st)))))
   :hints (("Goal" :induct (mandrill-formal-kernels::tf-parse-directives-loop
                            s idx len default-lvl rev-rules)
                   :in-theory (disable mandrill-formal-kernels::tf-level-p
                                       mandrill-formal-kernels::tf-rule-p
                                       mandrill-formal-kernels::tf-rules-p
                                       mandrill-formal-kernels::parse-tracing-level-token
                                       mandrill-formal-kernels::valid-tracing-target-p
                                       mandrill-formal-kernels::normalize-filter-rules
                                       mandrill-formal-kernels::tf-trim-string
                                       mandrill-formal-kernels::tf-find-char
                                       subseq)))))

(local
 (defthm tf-level-p-of-select-longest-rule-model
   (implies (and (mandrill-formal-kernels::tf-rules-p rules)
                 (mandrill-formal-kernels::tf-level-p best-lvl)
                 (mandrill-formal-kernels::tf-level-p default-lvl))
            (mandrill-formal-kernels::tf-level-p
             (mandrill-formal-kernels::tf-select-longest-rule
              rules target has-best-p best-len best-lvl default-lvl)))))

;;; Longest-prefix helper predicate & inductive preservation ------------------

(defun tf-all-matches-shorter-than-p (rules target bound)
  "Every rule in `rules` that matches `target` has prefix length strictly less than `bound`."
  (declare (xargs :guard (and (mandrill-formal-kernels::tf-rules-p rules)
                              (stringp target)
                              (natp bound))))
  (if (atom rules)
      t
    (and (implies (mandrill-formal-kernels::tracing-target-matches-prefix-p
                   target (caar rules))
                  (< (length (caar rules)) bound))
         (tf-all-matches-shorter-than-p (cdr rules) target bound))))

(defun tf-has-rule-p (prefix lvl rules)
  (declare (xargs :guard (mandrill-formal-kernels::tf-rules-p rules)))
  (cond
    ((atom rules) nil)
    ((and (equal (caar rules) prefix)
          (equal (cdar rules) lvl))
     t)
    (t (tf-has-rule-p prefix lvl (cdr rules)))))

(defun tf-other-matches-strictly-shorter-p (rules target winner-prefix)
  "Every rule in `rules` with key != `winner-prefix` that matches `target` has
prefix length strictly shorter than `(length winner-prefix)`."
  (declare (xargs :guard (and (mandrill-formal-kernels::tf-rules-p rules)
                              (stringp target)
                              (stringp winner-prefix))))
  (if (atom rules)
      t
    (and (implies (and (not (equal (caar rules) winner-prefix))
                       (mandrill-formal-kernels::tracing-target-matches-prefix-p
                        target (caar rules)))
                  (< (length (caar rules)) (length winner-prefix)))
         (tf-other-matches-strictly-shorter-p (cdr rules) target winner-prefix))))

(local
 (defthm tf-assoc-has-key-when-has-rule
   (implies (tf-has-rule-p prefix lvl rules)
            (mandrill-formal-kernels::tf-assoc-has-key-p prefix rules))))

(local
 (defthm tf-select-longest-rule-keeps-best-when-rest-shorter
   (implies (and (natp best-len)
                 (tf-all-matches-shorter-than-p rules target best-len))
            (equal (mandrill-formal-kernels::tf-select-longest-rule
                    rules target t best-len best-lvl default-lvl)
                   best-lvl))
   :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tracing-target-matches-prefix-p
                                       length)))))

(local
 (defthm tf-all-matches-shorter-when-no-longer-and-unique
   (implies (and (tf-other-matches-strictly-shorter-p rules target winner)
                 (not (mandrill-formal-kernels::tf-assoc-has-key-p winner rules)))
            (tf-all-matches-shorter-than-p rules target (length winner)))
   :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tracing-target-matches-prefix-p
                                       length)))))

(local
 (defthm tf-select-longest-rule-picks-unique-longest-match
   (implies (and (stringp winner-prefix)
                 (mandrill-formal-kernels::tracing-target-matches-prefix-p target winner-prefix)
                 (tf-has-rule-p winner-prefix winner-lvl rules)
                 (tf-rules-unique-keys-p rules)
                 (tf-other-matches-strictly-shorter-p rules target winner-prefix)
                 (or (not has-best-p)
                     (< best-len (length winner-prefix))))
            (equal (mandrill-formal-kernels::tf-select-longest-rule
                    rules target has-best-p best-len best-lvl default-lvl)
                   winner-lvl))
   :hints (("Goal" :induct (mandrill-formal-kernels::tf-select-longest-rule
                            rules target has-best-p best-len best-lvl default-lvl)
                   :in-theory (disable mandrill-formal-kernels::tracing-target-matches-prefix-p
                                       length)))))

;;; ===========================================================================
;;; Mandatory Domain 13 Theorems 1–10
;;; ===========================================================================

;; Theorem 1: Case-insensitive level token parser maps every valid spelling & rejects unknown.
(defthm parse-tracing-level-token-case-insensitive-sound
  (and (equal (mandrill-formal-kernels::parse-tracing-level-token "off") :off)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "OFF") :off)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "none") :off)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "NoNe") :off)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "error") :error)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "ERROR") :error)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "warn") :warn)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "WARNING") :warn)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "info") :info)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "Info") :info)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "debug") :debug)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "DEBUG") :debug)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "trace") :trace)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "TRACE") :trace)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "") :invalid)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "verbose") :invalid)
       (equal (mandrill-formal-kernels::parse-tracing-level-token "fatal") :invalid)
       (equal (mandrill-formal-kernels::parse-tracing-level-token 42) :invalid)))

;; Theorem 2: Empty/whitespace directive string parses to `(:ok (:off . nil))`.
(defthm parse-tracing-directives-empty-is-off
  (and (equal (mandrill-formal-kernels::parse-tracing-directives "")
              (list :ok (cons :off nil)))
       (equal (mandrill-formal-kernels::parse-tracing-directives "   ")
              (list :ok (cons :off nil)))))

;; Theorem 3: Every accepted directive string yields a well-formed, normalized filter state
;; with duplicate-free valid `::`-bounded target keys and valid tracing levels.
(defthm parse-tracing-directives-ok-implies-well-formed
  (let ((res (mandrill-formal-kernels::parse-tracing-directives raw-str)))
    (implies (equal (car res) :ok)
             (and (mandrill-formal-kernels::tf-filter-state-p (cadr res))
                  (tf-rules-unique-keys-p (cdr (cadr res))))))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tf-parse-directives-loop
                                      mandrill-formal-kernels::tf-trim-string))))

;; Theorem 4: Total fail-closed rejection of empty targets, empty module segments,
;; single-colon targets, and unknown levels.
(defthm parse-tracing-directives-rejects-malformed-syntax
  (and (equal (car (mandrill-formal-kernels::parse-tracing-directives "=info")) :err)
       (equal (car (mandrill-formal-kernels::parse-tracing-directives " =debug")) :err)
       (equal (car (mandrill-formal-kernels::parse-tracing-directives "a::::b=info")) :err)
       (equal (car (mandrill-formal-kernels::parse-tracing-directives "::a=info")) :err)
       (equal (car (mandrill-formal-kernels::parse-tracing-directives "a::=info")) :err)
       (equal (car (mandrill-formal-kernels::parse-tracing-directives "a:::b=info")) :err)
       (equal (car (mandrill-formal-kernels::parse-tracing-directives "a:b=info")) :err)
       (equal (car (mandrill-formal-kernels::parse-tracing-directives "a=bogus")) :err)
       (equal (car (mandrill-formal-kernels::parse-tracing-directives "bogus")) :err)
       (equal (car (mandrill-formal-kernels::parse-tracing-directives "a=info=debug")) :err)
       (equal (car (mandrill-formal-kernels::parse-tracing-directives nil)) :err)))

;; Theorem 5: General exact `::` module-boundary matching law.
(defthm tracing-target-matches-prefix-boundary-law
  (implies (and (stringp target)
                (stringp prefix)
                (mandrill-formal-kernels::tracing-target-matches-prefix-p target prefix))
           (and (> (length prefix) 0)
                (or (equal target prefix)
                    (and (>= (length target) (+ (length prefix) 2))
                         (equal (char target (length prefix)) #\:)
                         (equal (char target (+ (length prefix) 1)) #\:))))))

;; Theorem 6: Eliminates `otel.rs:58` single-colon and partial-segment false matches.
(defthm tracing-target-boundary-rejects-partial-and-single-colon
  (and (mandrill-formal-kernels::tracing-target-matches-prefix-p "a::b::c" "a::b")
       (mandrill-formal-kernels::tracing-target-matches-prefix-p "a::b::c" "a")
       (not (mandrill-formal-kernels::tracing-target-matches-prefix-p "a::bc" "a::b"))
       (not (mandrill-formal-kernels::tracing-target-matches-prefix-p "a::bc::d" "a::b"))
       (not (mandrill-formal-kernels::tracing-target-matches-prefix-p "a:b" "a"))
       (not (mandrill-formal-kernels::tracing-target-matches-prefix-p "ab" "a"))))

;; Theorem 7: General longest-prefix specificity theorem (order-independent over normalized rules).
(defthm filter-longest-prefix-specificity-general
  (implies (and (stringp target)
                (stringp winner-prefix)
                (mandrill-formal-kernels::tf-rules-p rules)
                (mandrill-formal-kernels::tf-level-p default-level)
                (tf-rules-unique-keys-p rules)
                (tf-has-rule-p winner-prefix winner-lvl rules)
                (mandrill-formal-kernels::tracing-target-matches-prefix-p target winner-prefix)
                (tf-other-matches-strictly-shorter-p rules target winner-prefix))
           (equal (mandrill-formal-kernels::tf-effective-limit rules default-level target)
                  winner-lvl))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tracing-target-matches-prefix-p))))

;; Theorem 8: Concrete module-hierarchy specificity (`a::b::c` prefers `a::b` over `a`
;; regardless of rule order; `a::bc` ignores `a::b`; `a:b` ignores `a`).
(defthm filter-longest-prefix-prefers-more-specific-module
  (let ((r-ab-last  '(("a" . :error) ("a::b" . :debug)))
        (r-ab-first '(("a::b" . :debug) ("a" . :error))))
    (and (mandrill-formal-kernels::filter-allows-p r-ab-last :off "a::b::c" :debug)
         (mandrill-formal-kernels::filter-allows-p r-ab-first :off "a::b::c" :debug)
         (not (mandrill-formal-kernels::filter-allows-p r-ab-last :off "a::bc" :debug))
         (mandrill-formal-kernels::filter-allows-p r-ab-last :off "a::bc" :error)
         (not (mandrill-formal-kernels::filter-allows-p r-ab-last :off "a:b" :error)))))

;; Theorem 9: Level monotonicity — if `(target, lvl1)` is allowed and `lvl2 <= lvl1`
;; (at least as severe), then `(target, lvl2)` is also allowed.
(defthm filter-level-monotonicity
  (implies (and (mandrill-formal-kernels::filter-allows-p rules default-level target lvl1)
                (mandrill-formal-kernels::tf-event-level-p lvl2)
                (<= (mandrill-formal-kernels::tf-level-rank lvl2)
                    (mandrill-formal-kernels::tf-level-rank lvl1)))
           (mandrill-formal-kernels::filter-allows-p rules default-level target lvl2))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tf-effective-limit
                                      mandrill-formal-kernels::tf-rules-p))))

(local
 (defthm tf-effective-limit-when-nil
   (equal (mandrill-formal-kernels::tf-effective-limit nil default-level target)
          default-level)))

;; Theorem 10: `:off` dominance — denies ALL levels (including `:error`), both as default
;; and when selected by longest-prefix rule even if default is `:trace`.
(defthm filter-off-dominance
  (and (not (mandrill-formal-kernels::filter-allows-p nil :off target level))
       (implies (equal (mandrill-formal-kernels::tf-effective-limit rules default-level target)
                       :off)
                (not (mandrill-formal-kernels::filter-allows-p rules default-level target level)))
       (not (mandrill-formal-kernels::filter-allows-p
             '(("a" . :trace) ("a::b" . :off)) :trace "a::b::c" :error)))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tf-effective-limit
                                      mandrill-formal-kernels::tf-rules-p))))

;; Theorem 11: Atomic reload preserves `active-state` byte-for-byte on ANY malformed directive,
;; and installs a well-formed normalized state on success.
(defthm reload-filter-atomic-preserves-active-on-error
  (let ((parsed (mandrill-formal-kernels::parse-tracing-directives raw-str))
        (reloaded (mandrill-formal-kernels::reload-filter-atomic active-state raw-str)))
    (and (implies (not (equal (car parsed) :ok))
                  (and (equal (car reloaded) :err)
                       (equal (cadr reloaded) active-state)))
         (implies (equal (car parsed) :ok)
                  (and (equal (car reloaded) :ok)
                       (mandrill-formal-kernels::tf-filter-state-p (cadr reloaded))))))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::parse-tracing-directives)
                  :use ((:instance parse-tracing-directives-ok-implies-well-formed)))))
