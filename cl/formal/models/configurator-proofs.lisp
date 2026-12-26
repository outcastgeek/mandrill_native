;;;; cl/formal/models/configurator-proofs.lisp
;;;;
;;;; Domain 4 Inductive Proofs over `cl/formal/kernels/topo-sort-kernel.lisp`
;;;; and Pyramid Configurator Phase-2 conflict resolution:
;;;; - Deterministic Kahn termination, edge soundness, duplicate-free permutation,
;;;;   unknown-ref / self-loop / cycle completeness
;;;; - Pyramid tween anchor order (`INGRESS < EXCVIEW < MAIN`)
;;;; - Pyramid 8-stage view deriver security chain invariant
;;;; - Phase-2 include-level conflict resolution determinism
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/topo-sort-kernel")
(include-book "std/lists/top" :dir :system)

;;; Position & List Helpers ---------------------------------------------------

(defun index-of (x xs)
  (declare (xargs :guard (true-listp xs)))
  (cond ((atom xs) 0)
        ((equal x (car xs)) 0)
        (t (+ 1 (index-of x (cdr xs))))))

(defthm natp-of-index-of
  (natp (index-of x xs))
  :rule-classes (:rewrite :type-prescription))

(defun all-edges-in-names-p (edges names)
  (declare (xargs :guard (and (mandrill-formal-kernels::topo-edge-list-p edges)
                              (string-listp names))))
  (if (atom edges)
      t
    (and (member-equal (caar edges) names)
         (member-equal (cdar edges) names)
         (all-edges-in-names-p (cdr edges) names))))

(defun no-self-loops-p (edges)
  (declare (xargs :guard (mandrill-formal-kernels::topo-edge-list-p edges)))
  (if (atom edges)
      t
    (and (not (equal (caar edges) (cdar edges)))
         (no-self-loops-p (cdr edges)))))

;;; Structural Lemmas on `remove-string-once`, `find-first-ready-node`, `dedup-edges`

(local
 (defthm member-of-remove-string-once
   (implies (no-duplicatesp-equal xs)
            (iff (member-equal y (mandrill-formal-kernels::remove-string-once x xs))
                 (and (not (equal y x))
                      (member-equal y xs))))))

(local
 (defthm no-duplicatesp-of-remove-string-once
   (implies (no-duplicatesp-equal xs)
            (no-duplicatesp-equal (mandrill-formal-kernels::remove-string-once x xs)))))

(local
 (defthm len-of-remove-string-once
   (implies (member-equal x xs)
            (equal (len (mandrill-formal-kernels::remove-string-once x xs))
                   (- (len xs) 1)))))

(local
 (defthm member-of-find-first-ready-node-global
   (implies (mandrill-formal-kernels::find-first-ready-node scan remaining edges)
            (member-equal (mandrill-formal-kernels::find-first-ready-node scan remaining edges)
                          scan))))

(local
 (defthm not-has-incoming-of-find-first-ready-node
   (implies (mandrill-formal-kernels::find-first-ready-node scan remaining edges)
            (not (mandrill-formal-kernels::has-incoming-from-remaining-p
                  (mandrill-formal-kernels::find-first-ready-node scan remaining edges)
                  remaining edges)))))

(local
 (defthm has-incoming-from-remaining-complete
   (implies (and (member-equal (cons u v) edges)
                 (member-equal u remaining))
            (mandrill-formal-kernels::has-incoming-from-remaining-p v remaining edges))))

(local
 (defthm no-edge-into-ready-node
   (implies (and (mandrill-formal-kernels::find-first-ready-node scan remaining edges)
                 (member-equal u remaining))
            (not (member-equal
                  (cons u (mandrill-formal-kernels::find-first-ready-node scan remaining edges))
                  edges)))
   :hints (("Goal" :use ((:instance not-has-incoming-of-find-first-ready-node)
                         (:instance has-incoming-from-remaining-complete
                                    (u u)
                                    (v (mandrill-formal-kernels::find-first-ready-node scan remaining edges))))
                   :in-theory (disable not-has-incoming-of-find-first-ready-node
                                       has-incoming-from-remaining-complete)))))

(local
 (defthm no-dups-from-find-duplicate-string-nil
   (implies (and (string-listp xs)
                 (no-duplicatesp-equal seen)
                 (not (mandrill-formal-kernels::find-duplicate-string xs seen)))
            (and (no-duplicatesp-equal xs)
                 (not (acl2::intersectp-equal xs seen))))))

(local
 (defthm find-unknown-edge-ref-nil-means-all-in-names
   (implies (and (mandrill-formal-kernels::topo-edge-list-p edges)
                 (not (mandrill-formal-kernels::find-unknown-edge-ref edges names)))
            (all-edges-in-names-p edges names))))

(local
 (defthm find-self-loop-edge-nil-means-no-self-loops
   (implies (and (mandrill-formal-kernels::topo-edge-list-p edges)
                 (not (mandrill-formal-kernels::find-self-loop-edge edges)))
            (no-self-loops-p edges))))

(local
 (defthm member-of-dedup-edges
   (iff (member-equal e (mandrill-formal-kernels::dedup-edges es acc))
        (or (member-equal e es) (member-equal e acc)))))

;;; Direct (Non-Accumulator) Specification for `kahn-loop` --------------------

(local
 (defun kahn-direct (remaining edges)
   (declare (xargs :measure (len remaining)))
   (if (atom remaining)
       (list :ok nil)
     (let ((pick (mandrill-formal-kernels::find-first-ready-node remaining remaining edges)))
       (if (null pick)
           (list :err :cycle remaining)
         (let ((rest (kahn-direct (mandrill-formal-kernels::remove-string-once pick remaining) edges)))
           (if (equal (car rest) :ok)
               (list :ok (cons pick (cadr rest)))
             rest)))))))

(local
 (defthm kahn-loop-equals-kahn-direct
   (let ((base (kahn-direct remaining edges)))
     (equal (mandrill-formal-kernels::kahn-loop remaining edges acc-rev)
            (if (equal (car base) :ok)
                (list :ok (append (acl2::rev acc-rev) (cadr base)))
              base)))
   :hints (("Goal" :induct (mandrill-formal-kernels::kahn-loop remaining edges acc-rev)
                   :in-theory (disable mandrill-formal-kernels::find-first-ready-node
                                       mandrill-formal-kernels::remove-string-once
                                       mandrill-formal-kernels::has-incoming-from-remaining-p)))))

(local
 (defthm kahn-direct-member-iff
   (implies (and (no-duplicatesp-equal remaining)
                 (equal (car (kahn-direct remaining edges)) :ok))
            (iff (member-equal x (cadr (kahn-direct remaining edges)))
                 (member-equal x remaining)))
   :hints (("Goal" :induct (kahn-direct remaining edges)
                   :in-theory (disable mandrill-formal-kernels::find-first-ready-node
                                       mandrill-formal-kernels::remove-string-once
                                       mandrill-formal-kernels::has-incoming-from-remaining-p)))))

(local
 (defthm kahn-direct-member-and-nodups-and-len
   (implies (and (no-duplicatesp-equal remaining)
                 (equal (car (kahn-direct remaining edges)) :ok))
            (let ((out (cadr (kahn-direct remaining edges))))
              (and (true-listp out)
                   (no-duplicatesp-equal out)
                   (equal (len out) (len remaining)))))
   :hints (("Goal" :induct (kahn-direct remaining edges)
                   :in-theory (disable mandrill-formal-kernels::find-first-ready-node
                                       mandrill-formal-kernels::remove-string-once
                                       mandrill-formal-kernels::has-incoming-from-remaining-p)))))

(local
 (defthm kahn-direct-edges-respected
   (implies (and (no-duplicatesp-equal remaining)
                 (member-equal (cons u v) edges)
                 (member-equal u remaining)
                 (member-equal v remaining)
                 (not (equal u v))
                 (equal (car (kahn-direct remaining edges)) :ok))
            (< (index-of u (cadr (kahn-direct remaining edges)))
               (index-of v (cadr (kahn-direct remaining edges)))))
   :hints (("Goal" :induct (kahn-direct remaining edges)
                   :in-theory (disable mandrill-formal-kernels::find-first-ready-node
                                       mandrill-formal-kernels::remove-string-once
                                       mandrill-formal-kernels::has-incoming-from-remaining-p)))))

(local
 (defthm all-edges-in-names-member
   (implies (and (all-edges-in-names-p edges names)
                 (member-equal (cons u v) edges))
            (and (member-equal u names)
                 (member-equal v names)))))

(local
 (defthm no-self-loops-member
   (implies (and (no-self-loops-p edges)
                 (member-equal (cons u v) edges))
            (not (equal u v)))))

(local
 (defthm stringp-when-member-string-list
   (implies (and (string-listp xs)
                 (member-equal x xs))
            (stringp x))))

(local
 (defthm string-listp-of-remove-string-once-model
   (implies (string-listp xs)
            (string-listp (mandrill-formal-kernels::remove-string-once x xs)))))

(local
 (defthm string-listp-of-topo-item-names-model
   (implies (mandrill-formal-kernels::topo-item-list-p items)
            (string-listp (mandrill-formal-kernels::topo-item-names items)))))

(local
 (defthm topo-edge-list-p-of-make-over-edges-model
   (implies (and (stringp from) (string-listp targets))
            (mandrill-formal-kernels::topo-edge-list-p
             (mandrill-formal-kernels::make-over-edges from targets)))))

(local
 (defthm topo-edge-list-p-of-make-under-edges-model
   (implies (and (stringp to) (string-listp targets))
            (mandrill-formal-kernels::topo-edge-list-p
             (mandrill-formal-kernels::make-under-edges to targets)))))

(local
 (defthm topo-edge-list-p-of-append-model
   (implies (and (mandrill-formal-kernels::topo-edge-list-p a)
                 (mandrill-formal-kernels::topo-edge-list-p b))
            (mandrill-formal-kernels::topo-edge-list-p (append a b)))))

(local
 (defthm topo-edge-list-p-of-collect-item-edges-model
   (implies (mandrill-formal-kernels::topo-item-list-p items)
            (mandrill-formal-kernels::topo-edge-list-p
             (mandrill-formal-kernels::collect-item-edges items)))))

(local
 (defthm topo-edge-list-p-of-dedup-edges-model
   (implies (and (mandrill-formal-kernels::topo-edge-list-p es)
                 (mandrill-formal-kernels::topo-edge-list-p acc))
            (mandrill-formal-kernels::topo-edge-list-p
             (mandrill-formal-kernels::dedup-edges es acc)))))

(local
 (defthm string-listp-of-kahn-direct
   (implies (and (string-listp remaining)
                 (equal (car (kahn-direct remaining edges)) :ok))
            (string-listp (cadr (kahn-direct remaining edges))))
   :hints (("Goal" :induct (kahn-direct remaining edges)
                   :in-theory (disable mandrill-formal-kernels::find-first-ready-node
                                       mandrill-formal-kernels::remove-string-once
                                       mandrill-formal-kernels::has-incoming-from-remaining-p)))))

(local
 (defthm car-of-kahn-direct-when-not-ok
   (implies (not (equal (car (kahn-direct remaining edges)) :ok))
            (equal (car (kahn-direct remaining edges)) :err))
   :hints (("Goal" :induct (kahn-direct remaining edges)
                   :in-theory (disable mandrill-formal-kernels::find-first-ready-node
                                       mandrill-formal-kernels::remove-string-once
                                       mandrill-formal-kernels::has-incoming-from-remaining-p)))))

;;; ===========================================================================
;;; Mandatory Domain 4 Theorems 1–4 (Kahn Topological Sort)
;;; ===========================================================================

;; Theorem 1: Termination & Total Well-Typed Result Shape
(defthm topo-sort-termination
  (implies (mandrill-formal-kernels::topo-item-list-p items)
           (let ((res (mandrill-formal-kernels::topo-sort-kernel items)))
             (or (and (equal (car res) :ok)
                      (string-listp (cadr res)))
                 (equal (car res) :err))))
  :hints (("Goal" :in-theory (disable kahn-direct
                                      mandrill-formal-kernels::kahn-loop
                                      mandrill-formal-kernels::find-duplicate-string
                                      mandrill-formal-kernels::find-unknown-edge-ref
                                      mandrill-formal-kernels::find-self-loop-edge
                                      mandrill-formal-kernels::dedup-edges
                                      mandrill-formal-kernels::collect-item-edges))))

;; Theorem 2: Every edge `(u . v)` from `:over` or `:under` is strictly respected.
(defthm topo-sort-soundness-edges-respected
  (implies (and (mandrill-formal-kernels::topo-item-list-p items)
                (equal (car (mandrill-formal-kernels::topo-sort-kernel items)) :ok)
                (member-equal (cons u v) (mandrill-formal-kernels::collect-item-edges items)))
           (< (index-of u (cadr (mandrill-formal-kernels::topo-sort-kernel items)))
              (index-of v (cadr (mandrill-formal-kernels::topo-sort-kernel items)))))
  :hints (("Goal"
           :use ((:instance no-dups-from-find-duplicate-string-nil
                            (xs (mandrill-formal-kernels::topo-item-names items))
                            (seen nil))
                 (:instance kahn-direct-edges-respected
                            (remaining (mandrill-formal-kernels::topo-item-names items))
                            (edges (mandrill-formal-kernels::dedup-edges
                                    (mandrill-formal-kernels::collect-item-edges items) nil))
                            (u u) (v v))
                 (:instance all-edges-in-names-member
                            (edges (mandrill-formal-kernels::dedup-edges
                                    (mandrill-formal-kernels::collect-item-edges items) nil))
                            (names (mandrill-formal-kernels::topo-item-names items))
                            (u u) (v v))
                 (:instance no-self-loops-member
                            (edges (mandrill-formal-kernels::dedup-edges
                                    (mandrill-formal-kernels::collect-item-edges items) nil))
                            (u u) (v v)))
           :in-theory (disable kahn-direct
                               kahn-direct-edges-respected
                               all-edges-in-names-member
                               no-self-loops-member
                               mandrill-formal-kernels::kahn-loop
                               mandrill-formal-kernels::find-duplicate-string
                               mandrill-formal-kernels::find-unknown-edge-ref
                               mandrill-formal-kernels::find-self-loop-edge
                               mandrill-formal-kernels::dedup-edges
                               mandrill-formal-kernels::collect-item-edges
                               mandrill-formal-kernels::topo-item-names
                               mandrill-formal-kernels::topo-item-list-p))))

;; Theorem 3: Output is a duplicate-free permutation of `(topo-item-names items)`.
(defthm topo-sort-permutation-no-dups
  (implies (and (mandrill-formal-kernels::topo-item-list-p items)
                (equal (car (mandrill-formal-kernels::topo-sort-kernel items)) :ok))
           (let ((ordered (cadr (mandrill-formal-kernels::topo-sort-kernel items)))
                 (names   (mandrill-formal-kernels::topo-item-names items)))
             (and (no-duplicatesp-equal ordered)
                  (equal (len ordered) (len names))
                  (iff (member-equal x ordered) (member-equal x names)))))
  :hints (("Goal"
           :use ((:instance no-dups-from-find-duplicate-string-nil
                            (xs (mandrill-formal-kernels::topo-item-names items))
                            (seen nil))
                 (:instance kahn-direct-member-and-nodups-and-len
                            (remaining (mandrill-formal-kernels::topo-item-names items))
                            (edges (mandrill-formal-kernels::dedup-edges
                                    (mandrill-formal-kernels::collect-item-edges items) nil)))
                 (:instance kahn-direct-member-iff
                            (remaining (mandrill-formal-kernels::topo-item-names items))
                            (edges (mandrill-formal-kernels::dedup-edges
                                    (mandrill-formal-kernels::collect-item-edges items) nil))
                            (x x)))
           :in-theory (disable kahn-direct
                               kahn-direct-member-and-nodups-and-len
                               kahn-direct-member-iff
                               mandrill-formal-kernels::kahn-loop
                               mandrill-formal-kernels::find-duplicate-string
                               mandrill-formal-kernels::find-unknown-edge-ref
                               mandrill-formal-kernels::find-self-loop-edge
                               mandrill-formal-kernels::dedup-edges
                               mandrill-formal-kernels::collect-item-edges
                               mandrill-formal-kernels::topo-item-names
                               mandrill-formal-kernels::topo-item-list-p))))

;; Theorem 4: Completeness against unknown references, self-loops, and 2-cycles/n-cycles.
(defthm topo-sort-cycle-and-unknown-completeness
  (implies (mandrill-formal-kernels::topo-item-list-p items)
           (and
            ;; Unknown reference (when no duplicate names) -> (:err :unknown-ref ...)
            (implies (and (not (mandrill-formal-kernels::find-duplicate-string
                                (mandrill-formal-kernels::topo-item-names items) nil))
                          (mandrill-formal-kernels::find-unknown-edge-ref
                           (mandrill-formal-kernels::dedup-edges
                            (mandrill-formal-kernels::collect-item-edges items) nil)
                           (mandrill-formal-kernels::topo-item-names items)))
                     (and (equal (car (mandrill-formal-kernels::topo-sort-kernel items)) :err)
                          (equal (cadr (mandrill-formal-kernels::topo-sort-kernel items)) :unknown-ref)))
            ;; Any self-loop `(u . u)` -> NEVER returns :ok
            (implies (member-equal (cons u u)
                                   (mandrill-formal-kernels::collect-item-edges items))
                     (equal (car (mandrill-formal-kernels::topo-sort-kernel items)) :err))
            ;; Any mutual cycle `(u . v)` and `(v . u)` -> NEVER returns :ok
            (implies (and (member-equal (cons u v)
                                        (mandrill-formal-kernels::collect-item-edges items))
                          (member-equal (cons v u)
                                        (mandrill-formal-kernels::collect-item-edges items)))
                     (equal (car (mandrill-formal-kernels::topo-sort-kernel items)) :err))))
  :hints (("Goal" :use ((:instance topo-sort-soundness-edges-respected (u u) (v v))
                        (:instance topo-sort-soundness-edges-respected (u v) (v u))
                        (:instance topo-sort-soundness-edges-respected (u u) (v u)))
                  :in-theory (disable topo-sort-soundness-edges-respected))))

;;; ===========================================================================
;;; Mandatory Domain 4 Theorems 5 & 6 (Pyramid Anchors & 8-Stage Deriver Chain)
;;; ===========================================================================

;; Theorem 5: Pyramid tween anchors ALWAYS satisfy `INGRESS < EXCVIEW < MAIN`.
(defthm pyramid-tween-anchor-order-invariant
  (implies (and (mandrill-formal-kernels::topo-item-list-p items)
                (member-equal (cons "INGRESS" "EXCVIEW")
                              (mandrill-formal-kernels::collect-item-edges items))
                (member-equal (cons "EXCVIEW" "MAIN")
                              (mandrill-formal-kernels::collect-item-edges items))
                (equal (car (mandrill-formal-kernels::topo-sort-kernel items)) :ok))
           (let ((ord (cadr (mandrill-formal-kernels::topo-sort-kernel items))))
             (and (< (index-of "INGRESS" ord) (index-of "EXCVIEW" ord))
                  (< (index-of "EXCVIEW" ord) (index-of "MAIN" ord))
                  (< (index-of "INGRESS" ord) (index-of "MAIN" ord)))))
  :hints (("Goal" :use ((:instance topo-sort-soundness-edges-respected (u "INGRESS") (v "EXCVIEW"))
                        (:instance topo-sort-soundness-edges-respected (u "EXCVIEW") (v "MAIN")))
                  :in-theory (disable topo-sort-soundness-edges-respected
                                      mandrill-formal-kernels::topo-sort-kernel))))

;; Theorem 6: Pyramid 8-stage view deriver security chain invariant:
;; predicated < secured < csrf < wrapper < http-cache < rendered < decorated < user-view.
(defthm pyramid-deriver-security-chain-invariant
  (implies (and (mandrill-formal-kernels::topo-item-list-p items)
                (member-equal (cons "predicated" "secured")
                              (mandrill-formal-kernels::collect-item-edges items))
                (member-equal (cons "secured" "csrf")
                              (mandrill-formal-kernels::collect-item-edges items))
                (member-equal (cons "csrf" "wrapper")
                              (mandrill-formal-kernels::collect-item-edges items))
                (member-equal (cons "wrapper" "http-cache")
                              (mandrill-formal-kernels::collect-item-edges items))
                (member-equal (cons "http-cache" "rendered")
                              (mandrill-formal-kernels::collect-item-edges items))
                (member-equal (cons "rendered" "decorated")
                              (mandrill-formal-kernels::collect-item-edges items))
                (member-equal (cons "decorated" "user-view")
                              (mandrill-formal-kernels::collect-item-edges items))
                (equal (car (mandrill-formal-kernels::topo-sort-kernel items)) :ok))
           (let ((ord (cadr (mandrill-formal-kernels::topo-sort-kernel items))))
             (and (< (index-of "predicated" ord) (index-of "secured" ord))
                  (< (index-of "secured" ord) (index-of "csrf" ord))
                  (< (index-of "csrf" ord) (index-of "wrapper" ord))
                  (< (index-of "wrapper" ord) (index-of "http-cache" ord))
                  (< (index-of "http-cache" ord) (index-of "rendered" ord))
                  (< (index-of "rendered" ord) (index-of "decorated" ord))
                  (< (index-of "decorated" ord) (index-of "user-view" ord))
                  (< (index-of "secured" ord) (index-of "user-view" ord))
                  (< (index-of "csrf" ord) (index-of "user-view" ord)))))
  :hints (("Goal" :use ((:instance topo-sort-soundness-edges-respected (u "predicated") (v "secured"))
                        (:instance topo-sort-soundness-edges-respected (u "secured") (v "csrf"))
                        (:instance topo-sort-soundness-edges-respected (u "csrf") (v "wrapper"))
                        (:instance topo-sort-soundness-edges-respected (u "wrapper") (v "http-cache"))
                        (:instance topo-sort-soundness-edges-respected (u "http-cache") (v "rendered"))
                        (:instance topo-sort-soundness-edges-respected (u "rendered") (v "decorated"))
                        (:instance topo-sort-soundness-edges-respected (u "decorated") (v "user-view")))
                  :in-theory (disable topo-sort-soundness-edges-respected
                                      mandrill-formal-kernels::topo-sort-kernel))))

;;; ===========================================================================
;;; Mandatory Domain 4 Theorem 7 (Configurator Phase-2 Conflict Resolution)
;;; ===========================================================================

(defun resolve-two-phase2-entries (key lvl1 val1 lvl2 val2)
  "Exact model of Pyramid Configurator Phase-2 conflict resolver for identical KEY:
   strictly lower include-level overrides; identical include-level ALWAYS errors."
  (declare (xargs :guard (and (natp lvl1) (natp lvl2))))
  (cond ((< lvl1 lvl2) (list :ok key lvl1 val1))
        ((< lvl2 lvl1) (list :ok key lvl2 val2))
        (t             (list :err :conflict key))))

(defthm phase2-conflict-resolution-determinism
  (implies (and (natp lvl1) (natp lvl2))
           (and
            ;; Strictly lower include-level wins symmetrically (order-independent!)
            (implies (< lvl1 lvl2)
                     (and (equal (resolve-two-phase2-entries key lvl1 val1 lvl2 val2)
                                 (list :ok key lvl1 val1))
                          (equal (resolve-two-phase2-entries key lvl2 val2 lvl1 val1)
                                 (list :ok key lvl1 val1))))
            ;; Identical include-level conflicting definitions ALWAYS return (:err :conflict key)
            (implies (equal lvl1 lvl2)
                     (equal (resolve-two-phase2-entries key lvl1 val1 lvl2 val2)
                            (list :err :conflict key))))))
