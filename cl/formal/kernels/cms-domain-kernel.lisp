;;;; cl/formal/kernels/cms-domain-kernel.lisp
;;;;
;;;; Domain 22 (Part 2): Guard-verified pure ANSI-CL `crates/effect_cms`
;;;; domain kernel covering:
;;;;   - Temporal status & exact `breakdown_duration` conservation
;;;;   - Route modes, action codes & fail-closed RBAC + TOCTOU + CSRF gating
;;;;   - W7 validation-before-mutation & relation cardinality bounds
;;;;   - RFC 3986 `{id}` segment safety
;;;;   - Attachment single-hero promotion & order-preserving removal
;;;;   - SEO `noindex`, sitemap ISO-8601 `lastmod`, and slug length bounds
;;;; (extending Domain 10 `cms-capability-proofs.lisp`).
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `cl/formal/mandrill-formal-kernels.asd` with
;;;; ZERO ACL2 runtime packages loaded.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; ===========================================================================
;;; 1. Domain 22 CMS Constants
;;; ===========================================================================

;;; Temporal interval status tags (`effect_cms::temporal`)

(defun cms-tmp-upcoming ()
  "Temporal interval status tag for `Upcoming` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun cms-tmp-active ()
  "Temporal interval status tag for `Active` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun cms-tmp-ended ()
  "Temporal interval status tag for `Ended` (`2`)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun cms-tmp-unscheduled ()
  "Temporal interval status tag for `Unscheduled` (`3`)."
  (declare (xargs :guard t :verify-guards t))
  3)

;;; Routing mode tags (`effect_cms::routing`)

(defun cms-dom-route-unified ()
  "CMS route mode tag for `Unified` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun cms-dom-route-split ()
  "CMS route mode tag for `Split` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

;;; Attachment role tags (`effect_cms::attachments`)

(defun cms-att-role-gallery ()
  "Attachment role tag for `Gallery` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun cms-att-role-hero ()
  "Attachment role tag for `Hero` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun cms-att-role-document ()
  "Attachment role tag for `Document` (`2`)."
  (declare (xargs :guard t :verify-guards t))
  2)

;;; Management RBAC action codes (`effect_cms::access`)

(defun cms-dom-act-view ()
  "CMS management action tag for `view` (`0`, read-only)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun cms-dom-act-create ()
  "CMS management action tag for `create` (`1`, mutating)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun cms-dom-act-edit ()
  "CMS management action tag for `edit` (`2`, mutating)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun cms-dom-act-delete ()
  "CMS management action tag for `delete` (`3`, mutating)."
  (declare (xargs :guard t :verify-guards t))
  3)

;;; ===========================================================================
;;; 2. Internal Byte-List & Structural Helpers
;;; ===========================================================================

(defun cms-dom-byte-p (x)
  (declare (xargs :guard t :verify-guards t))
  (and (natp x) (<= x 255)))

(defun cms-dom-byte-list-p (codes)
  (declare (xargs :guard t :measure (len codes) :verify-guards t))
  (if (atom codes)
      (null codes)
    (and (cms-dom-byte-p (car codes))
         (cms-dom-byte-list-p (cdr codes)))))

(defun cms-dom-id-chars-safe-p (codes)
  (declare (xargs :guard (cms-dom-byte-list-p codes)
                  :measure (len codes)
                  :verify-guards t))
  (if (atom codes)
      t
    (let ((b (car codes)))
      (and (not (eql b 0))   ; NUL
           (not (eql b 47))  ; /
           (not (eql b 92))  ; \
           (cms-dom-id-chars-safe-p (cdr codes))))))

(defun cms-dom-has-dot-dot-p (codes)
  (declare (xargs :guard t :measure (len codes) :verify-guards t))
  (cond
    ((or (atom codes) (atom (cdr codes))) nil)
    ((and (eql (car codes) 46)
          (eql (cadr codes) 46))
     t)
    (t (cms-dom-has-dot-dot-p (cdr codes)))))

(defun cms-att-promote-hero-aux (roles cur-idx target-idx)
  (declare (xargs :guard (and (natp cur-idx) (natp target-idx))
                  :measure (len roles)
                  :verify-guards t))
  (if (atom roles)
      nil
    (let ((role (car roles)))
      (cons (cond
              ((eql cur-idx target-idx)
               (cms-att-role-hero))
              ((eql role (cms-att-role-hero))
               (cms-att-role-gallery))
              (t role))
            (cms-att-promote-hero-aux (cdr roles) (+ cur-idx 1) target-idx)))))

;;; ===========================================================================
;;; 3. Public Guard-Verified Validators & Pure CMS Domain Functions
;;; ===========================================================================

(defun cms-dom-id-segment-safe-p (codes)
  "True iff RFC 3986 `{id}` path segment byte list `codes` is non-empty, contains
only valid bytes (`0..255`), rejects `/` (`47`), `\\` (`92`), NUL (`0`), and
rejects any `..` traversal."
  (declare (xargs :guard t :verify-guards t))
  (if (and (consp codes)
           (cms-dom-byte-list-p codes)
           (cms-dom-id-chars-safe-p codes)
           (not (cms-dom-has-dot-dot-p codes)))
      t
    nil))

(defun cms-dom-access-allowed-p (is-authed has-res-perm toctou-ok is-mutating csrf-ok)
  "Fail-closed CMS management access gate:
Requires `is-authed`, per-resource permission `has-res-perm`, live TOCTOU check
`toctou-ok`, and `(or (not is-mutating) csrf-ok)` for mutating actions."
  (declare (xargs :guard t :verify-guards t))
  (if (and (equal is-authed t)
           (equal has-res-perm t)
           (equal toctou-ok t)
           (booleanp is-mutating)
           (or (not is-mutating)
               (equal csrf-ok t)))
      t
    nil))

(defun cms-val-may-execute-command-p (issue-count cancelled-p)
  "W7 validation-before-mutation gate: a CMS write command may execute iff
`issue-count == 0` AND `(not cancelled-p)`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (eql issue-count 0)
           (not cancelled-p))
      t
    nil))

(defun cms-val-relation-cardinality-ok-p (count min-bound max-bound)
  "True iff relation cardinality `count` satisfies `0 <= min-bound <= count <= max-bound`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (natp count)
           (natp min-bound)
           (natp max-bound)
           (<= min-bound max-bound)
           (<= min-bound count)
           (<= count max-bound))
      t
    nil))

(defun cms-tmp-breakdown-weeks (total-minutes)
  "Whole weeks in `total-minutes` (`floor(total-minutes / 10080)`)."
  (declare (xargs :guard t :verify-guards t))
  (floor (nfix total-minutes) 10080))

(defun cms-tmp-breakdown-days (total-minutes)
  "Remaining whole days in `total-minutes` (`0..6`)."
  (declare (xargs :guard t :verify-guards t))
  (floor (mod (nfix total-minutes) 10080) 1440))

(defun cms-tmp-breakdown-hours (total-minutes)
  "Remaining whole hours in `total-minutes` (`0..23`)."
  (declare (xargs :guard t :verify-guards t))
  (floor (mod (nfix total-minutes) 1440) 60))

(defun cms-tmp-breakdown-minutes (total-minutes)
  "Remaining minutes in `total-minutes` (`0..59`)."
  (declare (xargs :guard t :verify-guards t))
  (mod (nfix total-minutes) 60))

(defun cms-tmp-reconstruct-minutes (w d h m)
  "Reconstruct total minutes from `(w, d, h, m)`: `10080*w + 1440*d + 60*h + m`."
  (declare (xargs :guard t :verify-guards t))
  (+ (* (nfix w) 10080)
     (* (nfix d) 1440)
     (* (nfix h) 60)
     (nfix m)))

(defun cms-tmp-interval-status (now-min start-min duration-min has-start)
  "Partition time relative to `[start-min, start-min + duration-min)`:
- `Unscheduled (3)` if `(not has-start)` (or invalid timestamps/duration)
- `Upcoming (0)` if `now-min < start-min`
- `Active (1)` if `start-min <= now-min < start-min + duration-min`
- `Ended (2)` if `now-min >= start-min + duration-min`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((or (not has-start)
         (not (integerp now-min))
         (not (integerp start-min))
         (not (natp duration-min)))
     (cms-tmp-unscheduled))
    ((< now-min start-min)
     (cms-tmp-upcoming))
    ((< now-min (+ start-min duration-min))
     (cms-tmp-active))
    (t
     (cms-tmp-ended))))

(defun cms-att-count-heroes (roles)
  "Count the number of `hero (1)` entries in attachment role list `roles`."
  (declare (xargs :guard t :measure (len roles) :verify-guards t))
  (if (atom roles)
      0
    (+ (if (eql (car roles) (cms-att-role-hero)) 1 0)
       (cms-att-count-heroes (cdr roles)))))

(defun cms-att-promote-hero (roles target-idx)
  "Demote every existing `hero (1)` to `gallery (0)` and promote index `target-idx`
to `hero (1)`, preserving list length and element order."
  (declare (xargs :guard t :verify-guards t))
  (if (not (natp target-idx))
      (cms-att-promote-hero-aux roles 0 (len roles))
    (cms-att-promote-hero-aux roles 0 target-idx)))

(defun cms-att-remove-at (items idx)
  "Remove the element at 0-based index `idx` from `items`, preserving relative order
of all remaining elements."
  (declare (xargs :guard t :measure (len items) :verify-guards t))
  (cond
    ((atom items) nil)
    ((eql idx 0) (cdr items))
    ((posp idx) (cons (car items) (cms-att-remove-at (cdr items) (- idx 1))))
    (t items)))

(defun cms-seo-noindex-p (is-draft is-private explicitly-noindex)
  "True iff a CMS page must emit `noindex`: draft, private, or explicitly marked `noindex`."
  (declare (xargs :guard t :verify-guards t))
  (if (or is-draft is-private explicitly-noindex)
      t
    nil))

(defun cms-seo-lastmod-valid-p (year month day)
  "True iff `(year, month, day)` is a valid ISO-8601 sitemap `lastmod` date
within `year in 1970..9999`, `month in 1..12`, `day in 1..31`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (integerp year)
           (<= 1970 year)
           (<= year 9999)
           (integerp month)
           (<= 1 month)
           (<= month 12)
           (integerp day)
           (<= 1 day)
           (<= day 31))
      t
    nil))

(defun cms-dom-slug-len-valid-p (slug-len max-len)
  "True iff slug length satisfies `1 <= slug-len <= max-len` with positive bounds."
  (declare (xargs :guard t :verify-guards t))
  (if (and (posp slug-len)
           (posp max-len)
           (<= slug-len max-len))
      t
    nil))

;;; ===========================================================================
;;; 4. Platform CSRF Field-Name Fail-Closed Validator
;;; ===========================================================================

(defun cms-dom-ascii-ws-code-p (code)
  (declare (xargs :guard (natp code) :verify-guards t))
  (or (eql code 32)
      (eql code 9)
      (eql code 10)
      (eql code 13)
      (eql code 11)
      (eql code 12)))

(defun cms-dom-trim-start (s idx)
  (declare (xargs :guard (and (stringp s)
                              (natp idx)
                              (<= idx (length s)))
                  :measure (nfix (- (length s) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s)
                (natp idx)
                (< idx (length s))))
      (nfix idx)
    (if (cms-dom-ascii-ws-code-p (char-code (char s idx)))
        (cms-dom-trim-start s (+ idx 1))
      idx)))

(defun cms-dom-trim-end (s end)
  (declare (xargs :guard (and (stringp s)
                              (natp end)
                              (<= end (length s)))
                  :measure (nfix end)
                  :verify-guards t))
  (if (not (and (stringp s)
                (posp end)
                (<= end (length s))))
      (nfix end)
    (if (cms-dom-ascii-ws-code-p (char-code (char s (- end 1))))
        (cms-dom-trim-end s (- end 1))
      end)))

(defun cms-dom-csrf-slice-ok-p (s idx end)
  (declare (xargs :guard (and (stringp s)
                              (natp idx)
                              (natp end)
                              (<= idx end)
                              (<= end (length s)))
                  :measure (nfix (- (nfix end) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s)
                (natp idx)
                (natp end)
                (< idx end)
                (<= end (length s))))
      t
    (let ((code (char-code (char s idx))))
      (and (> code 32)
           (not (eql code 127))
           (cms-dom-csrf-slice-ok-p s (+ idx 1) end)))))

(defun cms-csrf-field-name-valid-p (name)
  "True iff `name` is a string whose trimmed value is non-empty and contains zero
ASCII whitespace or control characters (rejects `\"\"`, `\"   \"`, NUL, and
embedded whitespace/control chars), matching `cms/platform.rs` fail-closed validation."
  (declare (xargs :guard t :verify-guards t))
  (if (not (stringp name))
      nil
    (let* ((len   (length name))
           (start (cms-dom-trim-start name 0))
           (end   (cms-dom-trim-end name len)))
      (if (and (natp start)
               (natp end)
               (< start end)
               (<= end len)
               (cms-dom-csrf-slice-ok-p name start end))
          t
        nil))))
