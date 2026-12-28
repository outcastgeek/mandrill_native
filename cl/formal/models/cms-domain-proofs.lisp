;;;; cl/formal/models/cms-domain-proofs.lisp
;;;;
;;;; Domain 22 (Part 2) Inductive Proofs over
;;;; `cl/formal/kernels/cms-domain-kernel.lisp` covering full
;;;; `crates/effect_cms` domain invariants (extending Domain 10
;;;; `cms-capability-proofs.lisp`):
;;;;   1. Management & dashboard RBAC + fail-closed TOCTOU/CSRF gate
;;;;   2. W7 validation-before-mutation (0 command execution on issues/cancel)
;;;;   3. RFC 3986 `{id}` segment safety (rejects `/`, `\`, `\0`, `..`)
;;;;   4. Relation cardinality bounds (`min <= count <= max`)
;;;;   5. Attachment single-hero invariant & order-preserving removal (inductive)
;;;;   6. Exact `breakdown_duration` conservation & interval `temporal_status`
;;;;   7. SEO `noindex`, filter-toggle URL involution, sitemap `lastmod`, & slugs
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/cms-domain-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)
(include-book "arithmetic-3/floor-mod/floor-mod" :dir :system)

;;; ===========================================================================
;;; Part 1: Management & Dashboard RBAC + Fail-Closed TOCTOU/CSRF Gate
;;; ===========================================================================

(defthm cms-dom-access-allowed-iff
  (iff (mandrill-formal-kernels::cms-dom-access-allowed-p
        is-authed has-res-perm toctou-ok is-mutating csrf-ok)
       (and (equal is-authed t)
            (equal has-res-perm t)
            (equal toctou-ok t)
            (booleanp is-mutating)
            (or (not is-mutating)
                (equal csrf-ok t)))))

(defthm cms-dom-access-fails-closed-on-unauth-missing-perm-or-stale-toctou
  (and (equal (mandrill-formal-kernels::cms-dom-access-allowed-p
               nil has-res-perm toctou-ok is-mutating csrf-ok)
              nil)
       (equal (mandrill-formal-kernels::cms-dom-access-allowed-p
               is-authed nil toctou-ok is-mutating csrf-ok)
              nil)
       (equal (mandrill-formal-kernels::cms-dom-access-allowed-p
               is-authed has-res-perm nil is-mutating csrf-ok)
              nil)))

(defun cms-dom-action-is-mutating-p (action)
  (or (equal action (mandrill-formal-kernels::cms-dom-act-create))
      (equal action (mandrill-formal-kernels::cms-dom-act-edit))
      (equal action (mandrill-formal-kernels::cms-dom-act-delete))))

(defthm cms-dom-access-mutating-actions-require-csrf
  (and (equal (mandrill-formal-kernels::cms-dom-access-allowed-p
               is-authed has-res-perm toctou-ok
               (cms-dom-action-is-mutating-p (mandrill-formal-kernels::cms-dom-act-create))
               nil)
              nil)
       (equal (mandrill-formal-kernels::cms-dom-access-allowed-p
               is-authed has-res-perm toctou-ok
               (cms-dom-action-is-mutating-p (mandrill-formal-kernels::cms-dom-act-edit))
               nil)
              nil)
       (equal (mandrill-formal-kernels::cms-dom-access-allowed-p
               is-authed has-res-perm toctou-ok
               (cms-dom-action-is-mutating-p (mandrill-formal-kernels::cms-dom-act-delete))
               nil)
              nil)
       (equal (mandrill-formal-kernels::cms-dom-access-allowed-p
               t t t
               (cms-dom-action-is-mutating-p (mandrill-formal-kernels::cms-dom-act-view))
               nil)
              t)))

;;; Dashboard per-resource filter model
;;; Resource entry: `(cons resource-id view-perm)`

(defun cms-dom-filter-dashboard-resources (is-authed toctou-ok resources held-perms)
  "Emit ONLY resources for which the authenticated actor holds `<prefix>:view`."
  (cond
    ((endp resources) nil)
    ((mandrill-formal-kernels::cms-dom-access-allowed-p
      is-authed
      (if (member-equal (cdar resources) held-perms) t nil)
      toctou-ok
      nil
      nil)
     (cons (car resources)
           (cms-dom-filter-dashboard-resources
            is-authed toctou-ok (cdr resources) held-perms)))
    (t
     (cms-dom-filter-dashboard-resources
      is-authed toctou-ok (cdr resources) held-perms))))

(defthm cms-dom-dashboard-emits-only-permitted-resources
  (implies (member-equal entry
                         (cms-dom-filter-dashboard-resources
                          is-authed toctou-ok resources held-perms))
           (and (equal is-authed t)
                (equal toctou-ok t)
                (member-equal entry resources)
                (member-equal (cdr entry) held-perms)))
  :rule-classes nil)

(defthm cms-dom-dashboard-unpermitted-resource-never-emitted
  (implies (not (member-equal (cdr entry) held-perms))
           (not (member-equal entry
                              (cms-dom-filter-dashboard-resources
                               is-authed toctou-ok resources held-perms)))))

(defthm cms-dom-dashboard-unauthenticated-emits-empty
  (equal (cms-dom-filter-dashboard-resources nil toctou-ok resources held-perms)
         nil))

;;; ===========================================================================
;;; Part 2: W7 Validation-Before-Mutation
;;; ===========================================================================

(defthm cms-val-may-execute-command-iff
  (iff (mandrill-formal-kernels::cms-val-may-execute-command-p issue-count cancelled-p)
       (and (equal issue-count 0)
            (not cancelled-p))))

(defthm cms-val-zero-execution-when-issues-present-or-cancelled
  (and (implies (posp issue-count)
                (equal (mandrill-formal-kernels::cms-val-may-execute-command-p
                        issue-count cancelled-p)
                       nil))
       (implies cancelled-p
                (equal (mandrill-formal-kernels::cms-val-may-execute-command-p
                        issue-count cancelled-p)
                       nil))))

(defun cms-val-dispatch-step (executed-count issue-count cancelled-p)
  (if (mandrill-formal-kernels::cms-val-may-execute-command-p issue-count cancelled-p)
      (+ 1 (nfix executed-count))
    (nfix executed-count)))

(defun cms-val-all-invalid-or-cancelled-p (submissions)
  (if (endp submissions)
      t
    (let ((issue-count (caar submissions))
          (cancelled-p (cdar submissions)))
      (and (or (posp issue-count) cancelled-p)
           (cms-val-all-invalid-or-cancelled-p (cdr submissions))))))

(defun cms-val-run-submissions (executed-count submissions)
  (if (endp submissions)
      (nfix executed-count)
    (cms-val-run-submissions
     (cms-val-dispatch-step executed-count (caar submissions) (cdar submissions))
     (cdr submissions))))

(defthm cms-val-invalid-or-cancelled-trace-executes-zero-commands
  (implies (cms-val-all-invalid-or-cancelled-p submissions)
           (equal (cms-val-run-submissions 0 submissions) 0)))

;;; ===========================================================================
;;; Part 3: RFC 3986 `{id}` Segment Safety
;;; ===========================================================================

(local
 (defthm cms-dom-id-chars-safe-false-on-forbidden-byte
   (implies (and (member-equal b codes)
                 (or (equal b 0) (equal b 47) (equal b 92)))
            (equal (mandrill-formal-kernels::cms-dom-id-chars-safe-p codes)
                   nil))))

(local
 (defthm cms-dom-has-dot-dot-in-append
   (equal (mandrill-formal-kernels::cms-dom-has-dot-dot-p
           (append prefix (list* 46 46 suffix)))
          t)))

(defthm cms-dom-id-segment-rejects-empty-slash-backslash-nul-and-dot-dot
  (and (equal (mandrill-formal-kernels::cms-dom-id-segment-safe-p nil) nil)
       (implies (member-equal 47 codes)
                (equal (mandrill-formal-kernels::cms-dom-id-segment-safe-p codes) nil))
       (implies (member-equal 92 codes)
                (equal (mandrill-formal-kernels::cms-dom-id-segment-safe-p codes) nil))
       (implies (member-equal 0 codes)
                (equal (mandrill-formal-kernels::cms-dom-id-segment-safe-p codes) nil))
       (equal (mandrill-formal-kernels::cms-dom-id-segment-safe-p
               (append prefix (list* 46 46 suffix)))
              nil)
       ;; Canonical valid segment "post-42"
       (equal (mandrill-formal-kernels::cms-dom-id-segment-safe-p
               '(112 111 115 116 45 52 50))
              t)))

;;; ===========================================================================
;;; Part 4: Relation Cardinality Bounds
;;; ===========================================================================

(defthm cms-val-relation-cardinality-iff
  (iff (mandrill-formal-kernels::cms-val-relation-cardinality-ok-p
        count min-bound max-bound)
       (and (natp count)
            (natp min-bound)
            (natp max-bound)
            (<= min-bound max-bound)
            (<= min-bound count)
            (<= count max-bound))))

(defthm cms-val-relation-cardinality-rejects-violations
  (and (implies (and (natp count) (natp min-bound) (< count min-bound))
                (equal (mandrill-formal-kernels::cms-val-relation-cardinality-ok-p
                        count min-bound max-bound)
                       nil))
       (implies (and (natp count) (natp max-bound) (> count max-bound))
                (equal (mandrill-formal-kernels::cms-val-relation-cardinality-ok-p
                        count min-bound max-bound)
                       nil))
       (implies (and (natp min-bound) (natp max-bound) (> min-bound max-bound))
                (equal (mandrill-formal-kernels::cms-val-relation-cardinality-ok-p
                        count min-bound max-bound)
                       nil))))

;;; ===========================================================================
;;; Part 5: Attachment Single-Hero Invariant & Order-Preserving Removal
;;; ===========================================================================

(local
 (defthm cms-att-promote-hero-aux-len
   (equal (len (mandrill-formal-kernels::cms-att-promote-hero-aux
                roles cur-idx target-idx))
          (len roles))))

(defthm cms-att-promote-hero-preserves-len
  (equal (len (mandrill-formal-kernels::cms-att-promote-hero roles target-idx))
         (len roles)))

(local
 (defthm cms-att-count-heroes-of-promote-aux-out-of-range
   (implies (and (natp cur-idx)
                 (natp target-idx)
                 (or (< target-idx cur-idx)
                     (>= target-idx (+ cur-idx (len roles)))))
            (equal (mandrill-formal-kernels::cms-att-count-heroes
                    (mandrill-formal-kernels::cms-att-promote-hero-aux
                     roles cur-idx target-idx))
                   0))))

(local
 (defthm cms-att-count-heroes-of-promote-aux-in-range
   (implies (and (natp cur-idx)
                 (natp target-idx)
                 (<= cur-idx target-idx)
                 (< target-idx (+ cur-idx (len roles))))
            (equal (mandrill-formal-kernels::cms-att-count-heroes
                    (mandrill-formal-kernels::cms-att-promote-hero-aux
                     roles cur-idx target-idx))
                   1))))

(defthm cms-att-promote-hero-at-most-one-hero
  (<= (mandrill-formal-kernels::cms-att-count-heroes
       (mandrill-formal-kernels::cms-att-promote-hero roles target-idx))
      1)
  :hints (("Goal"
           :cases ((and (natp target-idx) (< target-idx (len roles))))
           :in-theory (disable mandrill-formal-kernels::cms-att-promote-hero-aux
                               mandrill-formal-kernels::cms-att-count-heroes))))

(defthm cms-att-promote-hero-in-bounds-exact-one-hero
  (implies (and (natp target-idx)
                (< target-idx (len roles)))
           (equal (mandrill-formal-kernels::cms-att-count-heroes
                   (mandrill-formal-kernels::cms-att-promote-hero roles target-idx))
                  1)))

(local
 (defthm cms-att-nth-of-promote-aux
   (implies (and (natp cur-idx)
                 (natp target-idx)
                 (natp k)
                 (< k (len roles)))
            (equal (nth k (mandrill-formal-kernels::cms-att-promote-hero-aux
                           roles cur-idx target-idx))
                   (cond
                     ((equal (+ cur-idx k) target-idx)
                      (mandrill-formal-kernels::cms-att-role-hero))
                     ((equal (nth k roles)
                             (mandrill-formal-kernels::cms-att-role-hero))
                      (mandrill-formal-kernels::cms-att-role-gallery))
                     (t (nth k roles)))))))

(defthm cms-att-promote-hero-sets-target-and-demotes-others
  (implies (and (natp target-idx)
                (natp k)
                (< k (len roles)))
           (equal (nth k (mandrill-formal-kernels::cms-att-promote-hero
                          roles target-idx))
                  (cond
                    ((equal k target-idx)
                     (mandrill-formal-kernels::cms-att-role-hero))
                    ((equal (nth k roles)
                            (mandrill-formal-kernels::cms-att-role-hero))
                     (mandrill-formal-kernels::cms-att-role-gallery))
                    (t (nth k roles))))))

(defthm cms-att-remove-at-in-bounds-decrements-len
  (implies (and (natp idx)
                (< idx (len items)))
           (equal (len (mandrill-formal-kernels::cms-att-remove-at items idx))
                  (- (len items) 1))))

(defthm cms-att-remove-at-preserves-relative-order
  (implies (and (natp idx)
                (natp k))
           (and (implies (< k idx)
                         (equal (nth k (mandrill-formal-kernels::cms-att-remove-at items idx))
                                (nth k items)))
                (implies (<= idx k)
                         (equal (nth k (mandrill-formal-kernels::cms-att-remove-at items idx))
                                (nth (+ k 1) items))))))

(defthm cms-att-remove-at-never-increases-hero-count
  (<= (mandrill-formal-kernels::cms-att-count-heroes
       (mandrill-formal-kernels::cms-att-remove-at roles idx))
      (mandrill-formal-kernels::cms-att-count-heroes roles)))

;;; ===========================================================================
;;; Part 6: Exact `breakdown_duration` Conservation & Interval `temporal_status`
;;; ===========================================================================

(defthm cms-tmp-breakdown-component-bounds
  (implies (natp total-minutes)
           (let ((w (mandrill-formal-kernels::cms-tmp-breakdown-weeks total-minutes))
                 (d (mandrill-formal-kernels::cms-tmp-breakdown-days total-minutes))
                 (h (mandrill-formal-kernels::cms-tmp-breakdown-hours total-minutes))
                 (m (mandrill-formal-kernels::cms-tmp-breakdown-minutes total-minutes)))
             (and (natp w)
                  (natp d) (< d 7)
                  (natp h) (< h 24)
                  (natp m) (< m 60)))))

(defthm cms-tmp-breakdown-exact-conservation
  (implies (natp total-minutes)
           (equal (mandrill-formal-kernels::cms-tmp-reconstruct-minutes
                   (mandrill-formal-kernels::cms-tmp-breakdown-weeks total-minutes)
                   (mandrill-formal-kernels::cms-tmp-breakdown-days total-minutes)
                   (mandrill-formal-kernels::cms-tmp-breakdown-hours total-minutes)
                   (mandrill-formal-kernels::cms-tmp-breakdown-minutes total-minutes))
                  total-minutes)))

(defthm cms-tmp-interval-status-unscheduled-when-no-start
  (equal (mandrill-formal-kernels::cms-tmp-interval-status
          now-min start-min duration-min nil)
         (mandrill-formal-kernels::cms-tmp-unscheduled)))

(defthm cms-tmp-interval-status-clean-time-partition
  (implies (and (integerp now-min)
                (integerp start-min)
                (natp duration-min))
           (and (iff (equal (mandrill-formal-kernels::cms-tmp-interval-status
                             now-min start-min duration-min t)
                            (mandrill-formal-kernels::cms-tmp-upcoming))
                     (< now-min start-min))
                (iff (equal (mandrill-formal-kernels::cms-tmp-interval-status
                             now-min start-min duration-min t)
                            (mandrill-formal-kernels::cms-tmp-active))
                     (and (posp duration-min)
                          (<= start-min now-min)
                          (< now-min (+ start-min duration-min))))
                (iff (equal (mandrill-formal-kernels::cms-tmp-interval-status
                             now-min start-min duration-min t)
                            (mandrill-formal-kernels::cms-tmp-ended))
                     (<= (+ start-min duration-min) now-min))))
  :rule-classes nil)

(defthm cms-tmp-zero-duration-never-active
  (not (equal (mandrill-formal-kernels::cms-tmp-interval-status
               now-min start-min 0 has-start)
              (mandrill-formal-kernels::cms-tmp-active))))

;;; ===========================================================================
;;; Part 7: SEO `noindex`, Filter-Toggle URL Involution, `lastmod`, & Slugs
;;; ===========================================================================

(defthm cms-seo-noindex-draft-private-or-explicit
  (and (equal (mandrill-formal-kernels::cms-seo-noindex-p t is-private exp) t)
       (equal (mandrill-formal-kernels::cms-seo-noindex-p is-draft t exp) t)
       (equal (mandrill-formal-kernels::cms-seo-noindex-p is-draft is-private t) t)
       (equal (mandrill-formal-kernels::cms-seo-noindex-p nil nil nil) nil)))

;;; Canonical strictly-ordered active-filter set model (URL query params)

(defun cms-flt-ordered-p (xs)
  (cond
    ((atom xs) (null xs))
    ((not (natp (car xs))) nil)
    ((atom (cdr xs)) (null (cdr xs)))
    (t (and (natp (cadr xs))
            (< (car xs) (cadr xs))
            (cms-flt-ordered-p (cdr xs))))))

(defun cms-flt-insert (k xs)
  (cond
    ((endp xs) (list k))
    ((equal k (car xs)) xs)
    ((< k (car xs)) (cons k xs))
    (t (cons (car xs) (cms-flt-insert k (cdr xs))))))

(defun cms-flt-remove (k xs)
  (cond
    ((endp xs) nil)
    ((equal k (car xs)) (cdr xs))
    ((< k (car xs)) xs)
    (t (cons (car xs) (cms-flt-remove k (cdr xs))))))

(defun cms-flt-toggle (k xs)
  "Toggle filter key `k` in canonical active-filter set `xs`."
  (if (member-equal k xs)
      (cms-flt-remove k xs)
    (cms-flt-insert k xs)))

(local
 (defthm cms-flt-ordered-not-member-when-less-than-car
   (implies (and (cms-flt-ordered-p xs)
                 (consp xs)
                 (natp k)
                 (< k (car xs)))
            (not (member-equal k xs)))))

(local
 (defthm cms-flt-member-of-insert
   (implies (and (cms-flt-ordered-p xs) (natp k))
            (iff (member-equal x (cms-flt-insert k xs))
                 (or (equal x k) (member-equal x xs))))))

(local
 (defthm cms-flt-member-of-remove
   (implies (and (cms-flt-ordered-p xs) (natp k))
            (iff (member-equal x (cms-flt-remove k xs))
                 (and (not (equal x k)) (member-equal x xs))))))

(local
 (defthm cms-flt-remove-of-insert-when-absent
   (implies (and (cms-flt-ordered-p xs)
                 (natp k)
                 (not (member-equal k xs)))
            (equal (cms-flt-remove k (cms-flt-insert k xs))
                   xs))))

(local
 (defthm cms-flt-insert-of-remove-when-present
   (implies (and (cms-flt-ordered-p xs)
                 (natp k)
                 (member-equal k xs))
            (equal (cms-flt-insert k (cms-flt-remove k xs))
                   xs))))

(defthm cms-flt-toggle-exact-involution
  (implies (and (cms-flt-ordered-p xs)
                (natp k))
           (equal (cms-flt-toggle k (cms-flt-toggle k xs))
                  xs)))

(defthm cms-seo-lastmod-valid-iff-and-rejections
  (and (iff (mandrill-formal-kernels::cms-seo-lastmod-valid-p year month day)
            (and (integerp year) (<= 1970 year) (<= year 9999)
                 (integerp month) (<= 1 month) (<= month 12)
                 (integerp day) (<= 1 day) (<= day 31)))
       (equal (mandrill-formal-kernels::cms-seo-lastmod-valid-p 1969 12 31) nil)
       (equal (mandrill-formal-kernels::cms-seo-lastmod-valid-p 10000 1 1) nil)
       (equal (mandrill-formal-kernels::cms-seo-lastmod-valid-p 2026 0 15) nil)
       (equal (mandrill-formal-kernels::cms-seo-lastmod-valid-p 2026 13 15) nil)
       (equal (mandrill-formal-kernels::cms-seo-lastmod-valid-p 2026 6 0) nil)
       (equal (mandrill-formal-kernels::cms-seo-lastmod-valid-p 2026 6 32) nil)
       (equal (mandrill-formal-kernels::cms-seo-lastmod-valid-p 2026 12 26) t)))

(defthm cms-dom-slug-len-valid-iff-and-rejections
  (and (iff (mandrill-formal-kernels::cms-dom-slug-len-valid-p slug-len max-len)
            (and (posp slug-len) (posp max-len) (<= slug-len max-len)))
       (equal (mandrill-formal-kernels::cms-dom-slug-len-valid-p 0 64) nil)
       (equal (mandrill-formal-kernels::cms-dom-slug-len-valid-p 65 64) nil)
       (equal (mandrill-formal-kernels::cms-dom-slug-len-valid-p 12 0) nil)
       (equal (mandrill-formal-kernels::cms-dom-slug-len-valid-p 12 64) t)))

(defthm cms-csrf-field-empty-rejected
  (and (equal (mandrill-formal-kernels::cms-csrf-field-name-valid-p "") nil)
       (equal (mandrill-formal-kernels::cms-csrf-field-name-valid-p "   ") nil)
       (equal (mandrill-formal-kernels::cms-csrf-field-name-valid-p "bad field") nil)
       (implies (not (stringp s))
                (equal (mandrill-formal-kernels::cms-csrf-field-name-valid-p s) nil))
       (equal (mandrill-formal-kernels::cms-csrf-field-name-valid-p "_csrf") t)
       (equal (mandrill-formal-kernels::cms-csrf-field-name-valid-p "  _csrf  ") t)))
