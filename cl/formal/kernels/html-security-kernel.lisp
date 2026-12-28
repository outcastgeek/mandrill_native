;;;; cl/formal/kernels/html-security-kernel.lisp
;;;;
;;;; Domain 22 (Part 1): Guard-verified pure ANSI-CL `crates/effect_html`
;;;; HTML5 / SVG / Datastar security validator, SSE single-line header safety,
;;;; shadow DOM / Datastar patch-mode validator, DSD Suspense fault-isolation,
;;;; and exact `HtmlRuntimeDemand` chunk-slot formula kernel
;;;; (extending Domain 9 `ffi-buffer-handle-kernel.lisp`).
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `cl/formal/mandrill-formal-kernels.asd` with
;;;; ZERO ACL2 runtime packages loaded.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; ===========================================================================
;;; 1. Domain 22 HTML / Datastar / DSD Suspense Constants
;;; ===========================================================================

;;; ShadowRootMode tags (`effect_html::elements`)

(defun html-sec-shadow-open ()
  "Declarative Shadow DOM mode tag for `open` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun html-sec-shadow-closed ()
  "Declarative Shadow DOM mode tag for `closed` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

;;; `@ui-sdk/core` component catalog cardinality (`effect_html::ui_sdk`)

(defun html-sec-ui-sdk-component-count ()
  "Exact number of supported `@ui-sdk/core` components (`34`)."
  (declare (xargs :guard t :verify-guards t))
  34)

;;; Datastar SSE patch-elements merge modes (`effect_html::datastar`)

(defun ds-patch-mode-outer ()
  "Datastar patch mode tag for `outer` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun ds-patch-mode-inner ()
  "Datastar patch mode tag for `inner` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun ds-patch-mode-replace ()
  "Datastar patch mode tag for `replace` (`2`)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun ds-patch-mode-prepend ()
  "Datastar patch mode tag for `prepend` (`3`)."
  (declare (xargs :guard t :verify-guards t))
  3)

(defun ds-patch-mode-append ()
  "Datastar patch mode tag for `append` (`4`)."
  (declare (xargs :guard t :verify-guards t))
  4)

(defun ds-patch-mode-before ()
  "Datastar patch mode tag for `before` (`5`)."
  (declare (xargs :guard t :verify-guards t))
  5)

(defun ds-patch-mode-after ()
  "Datastar patch mode tag for `after` (`6`)."
  (declare (xargs :guard t :verify-guards t))
  6)

(defun ds-patch-mode-remove ()
  "Datastar patch mode tag for `remove` (`7`)."
  (declare (xargs :guard t :verify-guards t))
  7)

;;; DSD Suspense boundary exit codes (`effect_html::suspense`)

(defun hsusp-exit-ok ()
  "Suspense boundary exit code: `Ok` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun hsusp-exit-slot-err ()
  "Suspense boundary exit code: `SlotErr` (`1`, isolated to slot fallback)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun hsusp-exit-timeout ()
  "Suspense boundary exit code: `BoundaryTimedOut` (`2`, isolated to slot fallback)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun hsusp-exit-die ()
  "Suspense boundary exit code: `Die` (`3`, immediate stream abort)."
  (declare (xargs :guard t :verify-guards t))
  3)

(defun hsusp-exit-mem-err ()
  "Suspense boundary exit code: `MemoryError` (`4`, immediate stream abort)."
  (declare (xargs :guard t :verify-guards t))
  4)

(defun hsusp-exit-interrupt ()
  "Suspense boundary exit code: `Interrupted` (`5`, immediate stream abort)."
  (declare (xargs :guard t :verify-guards t))
  5)

;;; ===========================================================================
;;; 2. Internal ASCII Byte-List & Case-Insensitive Matching Helpers
;;; ===========================================================================

(defun html-sec-byte-p (x)
  (declare (xargs :guard t :verify-guards t))
  (and (natp x) (<= x 255)))

(defun html-sec-byte-list-p (codes)
  (declare (xargs :guard t :measure (len codes) :verify-guards t))
  (if (atom codes)
      (null codes)
    (and (html-sec-byte-p (car codes))
         (html-sec-byte-list-p (cdr codes)))))

(defun html-sec-ascii-lower (code)
  (declare (xargs :guard (natp code) :verify-guards t))
  (if (and (>= code 65) (<= code 90))
      (+ code 32)
    code))

(defun html-sec-ascii-alpha-p (code)
  (declare (xargs :guard t :verify-guards t))
  (if (and (natp code)
           (or (and (>= code 65) (<= code 90))
               (and (>= code 97) (<= code 122))))
      t
    nil))

(defun html-sec-ascii-digit-p (code)
  (declare (xargs :guard t :verify-guards t))
  (if (and (natp code)
           (>= code 48)
           (<= code 57))
      t
    nil))

(defun html-sec-skip-spaces (codes)
  (declare (xargs :guard (html-sec-byte-list-p codes)
                  :measure (len codes)
                  :verify-guards t))
  (if (and (consp codes) (eql (car codes) 32))
      (html-sec-skip-spaces (cdr codes))
    codes))

(local
 (defthm html-sec-byte-list-p-of-skip-spaces
   (implies (html-sec-byte-list-p codes)
            (html-sec-byte-list-p (html-sec-skip-spaces codes)))))

(defun html-sec-ci-prefix-p (prefix codes)
  (declare (xargs :guard (and (html-sec-byte-list-p prefix)
                              (html-sec-byte-list-p codes))
                  :measure (len prefix)
                  :verify-guards t))
  (cond
    ((atom prefix) t)
    ((atom codes) nil)
    ((eql (html-sec-ascii-lower (car prefix))
          (html-sec-ascii-lower (car codes)))
     (html-sec-ci-prefix-p (cdr prefix) (cdr codes)))
    (t nil)))

(defun html-sec-ci-scheme-colon-p (scheme codes)
  "True iff `codes` begins with ASCII case-insensitive `scheme`, optional ASCII
spaces (`32`), and `:` (`58`)."
  (declare (xargs :guard (and (html-sec-byte-list-p scheme)
                              (html-sec-byte-list-p codes))
                  :measure (len scheme)
                  :verify-guards t))
  (cond
    ((atom scheme)
     (let ((after (html-sec-skip-spaces codes)))
       (and (consp after) (eql (car after) 58))))
    ((atom codes) nil)
    ((eql (html-sec-ascii-lower (car scheme))
          (html-sec-ascii-lower (car codes)))
     (html-sec-ci-scheme-colon-p (cdr scheme) (cdr codes)))
    (t nil)))

(defun html-sec-no-control-chars-p (codes)
  (declare (xargs :guard (html-sec-byte-list-p codes)
                  :measure (len codes)
                  :verify-guards t))
  (if (atom codes)
      t
    (let ((b (car codes)))
      (and (>= b 32)
           (not (eql b 127))
           (html-sec-no-control-chars-p (cdr codes))))))

(defun html-sec-contains-pair-p (b1 b2 codes)
  (declare (xargs :guard t :measure (len codes) :verify-guards t))
  (cond
    ((or (atom codes) (atom (cdr codes))) nil)
    ((and (equal (car codes) b1)
          (equal (cadr codes) b2))
     t)
    (t (html-sec-contains-pair-p b1 b2 (cdr codes)))))

(defun html-sec-no-sse-forbidden-p (codes)
  (declare (xargs :guard (html-sec-byte-list-p codes)
                  :measure (len codes)
                  :verify-guards t))
  (if (atom codes)
      t
    (let ((b (car codes)))
      (and (not (eql b 0))
           (not (eql b 10))
           (not (eql b 13))
           (html-sec-no-sse-forbidden-p (cdr codes))))))

(defun html-sec-str-ci-scan (a b idx)
  (declare (xargs :guard (and (stringp a)
                              (stringp b)
                              (natp idx)
                              (equal (length a) (length b))
                              (<= idx (length a)))
                  :measure (nfix (- (length a) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp a)
                (stringp b)
                (natp idx)
                (< idx (length a))
                (< idx (length b))))
      t
    (and (eql (html-sec-ascii-lower (char-code (char a idx)))
              (html-sec-ascii-lower (char-code (char b idx))))
         (html-sec-str-ci-scan a b (+ idx 1)))))

(defun html-sec-str-ci-equal-p (a b)
  (declare (xargs :guard (and (stringp a) (stringp b)) :verify-guards t))
  (and (equal (length a) (length b))
       (html-sec-str-ci-scan a b 0)))

;;; ===========================================================================
;;; 3. Public Guard-Verified Validators & Demand / Isolation Formulas
;;; ===========================================================================

(defun html-sec-ident-char-p (code)
  "True iff `code` is an ASCII identifier character in `[A-Za-z0-9_-]`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (natp code)
           (or (html-sec-ascii-alpha-p code)
               (html-sec-ascii-digit-p code)
               (eql code 95)  ; _
               (eql code 45))) ; -
      t
    nil))

(defun html-sec-ident-tail-p (codes)
  (declare (xargs :guard t :measure (len codes) :verify-guards t))
  (if (atom codes)
      (null codes)
    (and (html-sec-ident-char-p (car codes))
         (html-sec-ident-tail-p (cdr codes)))))

(defun html-sec-valid-ident-codes-p (codes)
  "True iff `codes` is a non-empty proper ASCII byte list matching `^[A-Za-z][A-Za-z0-9_-]*$`
(matching `effect_html::security` + `mandrill_comptime::html_ident`)."
  (declare (xargs :guard t :verify-guards t))
  (if (and (consp codes)
           (html-sec-ascii-alpha-p (car codes))
           (html-sec-ident-tail-p (cdr codes)))
      t
    nil))

(defun html-sec-event-handler-attr-p (codes)
  "True iff `codes` starts with an ASCII case-insensitive `on` prefix (inline event handler,
which must be rejected)."
  (declare (xargs :guard t :verify-guards t))
  (if (and (consp codes)
           (consp (cdr codes))
           (natp (car codes))
           (natp (cadr codes))
           (eql (html-sec-ascii-lower (car codes)) 111) ; o
           (eql (html-sec-ascii-lower (cadr codes)) 110)) ; n
      t
    nil))

(defun html-sec-url-attr-p (name)
  "True iff attribute `name` is a URL-bearing HTML/SVG attribute (case-insensitive):
`href`, `src`, `action`, `formaction`, `poster`, `cite`, or `xlink:href`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (stringp name)
           (or (html-sec-str-ci-equal-p name "href")
               (html-sec-str-ci-equal-p name "src")
               (html-sec-str-ci-equal-p name "action")
               (html-sec-str-ci-equal-p name "formaction")
               (html-sec-str-ci-equal-p name "poster")
               (html-sec-str-ci-equal-p name "cite")
               (html-sec-str-ci-equal-p name "xlink:href")))
      t
    nil))

(defun html-sec-after-colon (codes)
  "Return the suffix strictly following the first ASCII `:` (`58`) in `codes`, or `nil`."
  (declare (xargs :guard (html-sec-byte-list-p codes)
                  :measure (len codes)
                  :verify-guards t))
  (cond
    ((atom codes) nil)
    ((eql (car codes) 58) (cdr codes))
    (t (html-sec-after-colon (cdr codes)))))

(defun html-sec-safe-url-codes-p (codes)
  "True iff byte list `codes` is a safe URL matching `crates/effect_html/src/security.rs::is_safe_url_bytes`:
- Proper byte list (`0..255`)
- Zero ASCII control chars (`< 32` or `127`) anywhere in `codes`
- Rejects case-insensitive `javascript:` and `vbscript:` (ignoring leading/pre-colon spaces)
- Rejects case-insensitive `data:` UNLESS the suffix after `:` is the exact inert empty placeholder `data:,`."
  (declare (xargs :guard t :verify-guards t))
  (if (not (html-sec-byte-list-p codes))
      nil
    (if (not (html-sec-no-control-chars-p codes))
        nil
      (let ((trimmed (html-sec-skip-spaces codes)))
        (cond
          ;; javascript:
          ((html-sec-ci-scheme-colon-p '(106 97 118 97 115 99 114 105 112 116) trimmed)
           nil)
          ;; vbscript:
          ((html-sec-ci-scheme-colon-p '(118 98 115 99 114 105 112 116) trimmed)
           nil)
          ;; data: — permit ONLY the exact inert empty placeholder `data:,`
          ((html-sec-ci-scheme-colon-p '(100 97 116 97) trimmed)
           (if (equal (html-sec-after-colon trimmed) '(44))
               t
             nil))
          (t t))))))

(defun html-sec-comment-safe-p (codes)
  "True iff byte list `codes` is safe inside an HTML5 comment (rejects `--` and `-->` breakout)."
  (declare (xargs :guard t :verify-guards t))
  (if (and (html-sec-byte-list-p codes)
           (not (html-sec-contains-pair-p 45 45 codes)))
      t
    nil))

(defun html-sec-raw-text-safe-p (codes)
  "True iff byte list `codes` is safe inside an HTML5 raw-text element (rejects `</` closing-tag breakout)."
  (declare (xargs :guard t :verify-guards t))
  (if (and (html-sec-byte-list-p codes)
           (not (html-sec-contains-pair-p 60 47 codes)))
      t
    nil))

(defun html-sec-sse-line-safe-p (codes)
  "True iff byte list `codes` is safe for a single-line Datastar SSE header or event-id
(rejects CR `13`, LF `10`, and NUL `0`)."
  (declare (xargs :guard t :verify-guards t))
  (if (and (html-sec-byte-list-p codes)
           (html-sec-no-sse-forbidden-p codes))
      t
    nil))

(defun ds-patch-mode-valid-p (mode)
  "True iff `mode` is a valid Datastar patch-elements merge mode in `0..=7`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (natp mode)
           (<= mode (ds-patch-mode-remove)))
      t
    nil))

(defun html-sec-shadow-mode-valid-p (mode)
  "True iff `mode` is a valid Declarative Shadow DOM mode (`0` open or `1` closed)."
  (declare (xargs :guard t :verify-guards t))
  (if (or (eql mode (html-sec-shadow-open))
          (eql mode (html-sec-shadow-closed)))
      t
    nil))

(defun hsusp-chunk-slot-demand (max-streams max-suspense max-boundaries)
  "Exact `HtmlRuntimeDemand` chunk-slot formula:
`2 * max_streams + max_suspense * (max_boundaries + 2)`."
  (declare (xargs :guard t :verify-guards t))
  (let ((ms (nfix max-streams))
        (su (nfix max-suspense))
        (mb (nfix max-boundaries)))
    (+ (* 2 ms)
       (* su (+ mb 2)))))

(defun hsusp-fault-isolates-p (exit-code)
  "True iff a DSD Suspense boundary exit code isolates to its slot fallback
(`SlotErr (1)` or `BoundaryTimedOut (2)`); returns `nil` (immediate stream abort)
for `Die (3)`, `MemoryError (4)`, `Interrupted (5)`, or any non-isolated exit."
  (declare (xargs :guard t :verify-guards t))
  (if (or (eql exit-code (hsusp-exit-slot-err))
          (eql exit-code (hsusp-exit-timeout)))
      t
    nil))

;;; ===========================================================================
;;; 4. `HtmlRuntimeConfig` 8-Field Fail-Closed Validator (Zero Clamps)
;;; ===========================================================================

(defun html-sec-u32-max ()
  "Maximum unsigned 32-bit integer (`u32::MAX = 2^32 - 1`) for `MandrillHtmlRuntimeConfig`."
  (declare (xargs :guard t :verify-guards t))
  4294967295)

(defun html-sec-pos-u32-p (x)
  "True iff `x` is a positive unsigned 32-bit integer (`1 <= x <= u32::MAX`)."
  (declare (xargs :guard t :verify-guards t))
  (if (and (posp x) (<= x (html-sec-u32-max)))
      t
    nil))

(defun html-runtime-config-valid-p
    (max-concurrent-streams max-concurrent-suspense max-boundaries-per-suspense
     max-prefix-bytes max-suffix-bytes max-chunk-bytes
     max-sse-frame-bytes panic-message-bytes)
  "True iff all 8 `HtmlRuntimeConfig` fields are positive `u32` integers (`1 <= field <= u32::MAX`)
matching `crates/mandrill_runtime/src/html/streaming.rs::parse_html_runtime_config` fail-closed
with zero silent clamps, and `(hsusp-chunk-slot-demand ...)` is strictly positive."
  (declare (xargs :guard t :verify-guards t))
  (if (and (html-sec-pos-u32-p max-concurrent-streams)
           (html-sec-pos-u32-p max-concurrent-suspense)
           (html-sec-pos-u32-p max-boundaries-per-suspense)
           (html-sec-pos-u32-p max-prefix-bytes)
           (html-sec-pos-u32-p max-suffix-bytes)
           (html-sec-pos-u32-p max-chunk-bytes)
           (html-sec-pos-u32-p max-sse-frame-bytes)
           (html-sec-pos-u32-p panic-message-bytes)
           (posp (hsusp-chunk-slot-demand max-concurrent-streams
                                          max-concurrent-suspense
                                          max-boundaries-per-suspense)))
      t
    nil))

(defun validate-html-runtime-config
    (max-concurrent-streams max-concurrent-suspense max-boundaries-per-suspense
     max-prefix-bytes max-suffix-bytes max-chunk-bytes
     max-sse-frame-bytes panic-message-bytes)
  "Structured fail-closed validator for the 8-field `HtmlRuntimeConfig` matching Rust
`parse_html_runtime_config` (`MandrillHtmlRuntimeConfig`, zero clamps).
Returns `(:ok chunk-slot-demand)` where `chunk-slot-demand` is
`(hsusp-chunk-slot-demand max-concurrent-streams max-concurrent-suspense max-boundaries-per-suspense)`,
or `(:err reason-keyword)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (html-sec-pos-u32-p max-concurrent-streams))
     (list :err :invalid-max-concurrent-streams))
    ((not (html-sec-pos-u32-p max-concurrent-suspense))
     (list :err :invalid-max-concurrent-suspense))
    ((not (html-sec-pos-u32-p max-boundaries-per-suspense))
     (list :err :invalid-max-boundaries-per-suspense))
    ((not (html-sec-pos-u32-p max-prefix-bytes))
     (list :err :invalid-max-prefix-bytes))
    ((not (html-sec-pos-u32-p max-suffix-bytes))
     (list :err :invalid-max-suffix-bytes))
    ((not (html-sec-pos-u32-p max-chunk-bytes))
     (list :err :invalid-max-chunk-bytes))
    ((not (html-sec-pos-u32-p max-sse-frame-bytes))
     (list :err :invalid-max-sse-frame-bytes))
    ((not (html-sec-pos-u32-p panic-message-bytes))
     (list :err :invalid-panic-message-bytes))
    (t
     (let ((demand (hsusp-chunk-slot-demand max-concurrent-streams
                                            max-concurrent-suspense
                                            max-boundaries-per-suspense)))
       (if (posp demand)
           (list :ok demand)
         (list :err :non-positive-chunk-slot-demand))))))

;;; ===========================================================================
;;; 5. Capability-Typed `HtmlBuilder<CAPS>` Bitmask Guard Kernel
;;; ===========================================================================

(defun html-builder-caps-allowed-p (caps required)
  "True iff capability bitmask `caps` satisfies `required` (`(logand caps required) == required`)
with `natp` arguments, matching `effect_html::builder::HtmlBuilder<CAPS>`."
  (declare (xargs :guard (and (natp caps) (natp required))
                  :verify-guards t))
  (if (and (natp caps)
           (natp required)
           (eql (logand caps required) required))
      t
    nil))

(defun html-builder-narrow-caps (caps mask)
  "Narrow capability bitmask `caps` by `mask` via `(logand caps mask)`, matching
`effect_html::builder::HtmlBuilder::narrow`."
  (declare (xargs :guard (and (natp caps) (natp mask))
                  :verify-guards t))
  (logand (nfix caps) (nfix mask)))
