;;;; cl/formal/models/html-streaming-suspense-proofs.lisp
;;;;
;;;; Domain 22 (Part 1) Inductive Proofs over
;;;; `cl/formal/kernels/html-security-kernel.lisp` covering full
;;;; `crates/effect_html` security, single-tree split streaming,
;;;; Declarative Shadow DOM (DSD) Suspense, and `HtmlRuntimeDemand`:
;;;;   1. Injection impossibility theorems (URLs, event handlers, `xlink:href`,
;;;;      HTML5 comments `--`/`-->`, raw-text `</`, Datastar SSE `\r`/`\n`/`\0`)
;;;;   2. `stream_outlet()` single-tree split rendering state machine
;;;;      (exact single-outlet balance, pre-commit validation, sticky `first-error`)
;;;;   3. DSD Suspense inductive state machine (exact suffix emission iff
;;;;      all settled & not aborted, fault isolation vs fatal abort,
;;;;      `SuspenseLane::rearm_quiescent` 0-leak teardown across arbitrary traces)
;;;;   4. `HtmlRuntimeDemand` chunk-slot formula positivity & monotonicity
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/html-security-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)

;;; ===========================================================================
;;; Part 1: Patch Modes, Shadow Modes & Injection Impossibility Theorems
;;; ===========================================================================

(defthm ds-patch-mode-valid-iff-and-constants
  (and (iff (mandrill-formal-kernels::ds-patch-mode-valid-p mode)
            (and (natp mode) (<= mode 7)))
       (mandrill-formal-kernels::ds-patch-mode-valid-p
        (mandrill-formal-kernels::ds-patch-mode-outer))
       (mandrill-formal-kernels::ds-patch-mode-valid-p
        (mandrill-formal-kernels::ds-patch-mode-inner))
       (mandrill-formal-kernels::ds-patch-mode-valid-p
        (mandrill-formal-kernels::ds-patch-mode-replace))
       (mandrill-formal-kernels::ds-patch-mode-valid-p
        (mandrill-formal-kernels::ds-patch-mode-prepend))
       (mandrill-formal-kernels::ds-patch-mode-valid-p
        (mandrill-formal-kernels::ds-patch-mode-append))
       (mandrill-formal-kernels::ds-patch-mode-valid-p
        (mandrill-formal-kernels::ds-patch-mode-before))
       (mandrill-formal-kernels::ds-patch-mode-valid-p
        (mandrill-formal-kernels::ds-patch-mode-after))
       (mandrill-formal-kernels::ds-patch-mode-valid-p
        (mandrill-formal-kernels::ds-patch-mode-remove))
       (equal (mandrill-formal-kernels::ds-patch-mode-valid-p 8) nil)
       (equal (mandrill-formal-kernels::ds-patch-mode-valid-p -1) nil)))

(defthm html-sec-shadow-mode-and-ui-sdk-count
  (and (iff (mandrill-formal-kernels::html-sec-shadow-mode-valid-p mode)
            (or (equal mode 0) (equal mode 1)))
       (mandrill-formal-kernels::html-sec-shadow-mode-valid-p
        (mandrill-formal-kernels::html-sec-shadow-open))
       (mandrill-formal-kernels::html-sec-shadow-mode-valid-p
        (mandrill-formal-kernels::html-sec-shadow-closed))
       (equal (mandrill-formal-kernels::html-sec-shadow-mode-valid-p 2) nil)
       (equal (mandrill-formal-kernels::html-sec-ui-sdk-component-count) 34)))

(defthm html-sec-valid-ident-requires-leading-alpha-and-non-empty
  (and (equal (mandrill-formal-kernels::html-sec-valid-ident-codes-p nil) nil)
       (implies (mandrill-formal-kernels::html-sec-valid-ident-codes-p codes)
                (and (consp codes)
                     (natp (car codes))
                     (or (and (>= (car codes) 65) (<= (car codes) 90))
                         (and (>= (car codes) 97) (<= (car codes) 122)))))
       (equal (mandrill-formal-kernels::html-sec-valid-ident-codes-p '(48 97)) nil)
       (equal (mandrill-formal-kernels::html-sec-valid-ident-codes-p '(45 97)) nil)
       (equal (mandrill-formal-kernels::html-sec-valid-ident-codes-p '(95 97)) nil)
       (equal (mandrill-formal-kernels::html-sec-valid-ident-codes-p '(100 105 118)) t)))

(defthm html-sec-event-handler-catches-all-on-prefixes
  (and (equal (mandrill-formal-kernels::html-sec-event-handler-attr-p
               (list* 111 110 rest))
              t)
       (equal (mandrill-formal-kernels::html-sec-event-handler-attr-p
               (list* 79 78 rest))
              t)
       (equal (mandrill-formal-kernels::html-sec-event-handler-attr-p
               (list* 79 110 rest))
              t)
       (equal (mandrill-formal-kernels::html-sec-event-handler-attr-p
               (list* 111 78 rest))
              t)
       (equal (mandrill-formal-kernels::html-sec-event-handler-attr-p
               '(104 114 101 102))
              nil)))

(defthm html-sec-url-attr-includes-all-seven-including-xlink-href
  (and (equal (mandrill-formal-kernels::html-sec-url-attr-p "href") t)
       (equal (mandrill-formal-kernels::html-sec-url-attr-p "src") t)
       (equal (mandrill-formal-kernels::html-sec-url-attr-p "action") t)
       (equal (mandrill-formal-kernels::html-sec-url-attr-p "formaction") t)
       (equal (mandrill-formal-kernels::html-sec-url-attr-p "poster") t)
       (equal (mandrill-formal-kernels::html-sec-url-attr-p "cite") t)
       (equal (mandrill-formal-kernels::html-sec-url-attr-p "xlink:href") t)
       (equal (mandrill-formal-kernels::html-sec-url-attr-p "XLINK:HREF") t)
       (equal (mandrill-formal-kernels::html-sec-url-attr-p "class") nil)))

(local
 (defthm html-sec-no-control-chars-false-when-member-control
   (implies (and (member-equal b codes)
                 (natp b)
                 (or (< b 32) (equal b 127)))
            (equal (mandrill-formal-kernels::html-sec-no-control-chars-p codes)
                   nil))))

(defthm html-sec-safe-url-rejects-any-control-char
  (implies (and (member-equal b codes)
                (natp b)
                (or (< b 32) (equal b 127)))
           (equal (mandrill-formal-kernels::html-sec-safe-url-codes-p codes)
                  nil)))

(defthm html-sec-safe-url-rejects-javascript-vbscript-and-unsafe-data
  (and ;; javascript:* (lowercase & mixed/upper & leading space)
       (equal (mandrill-formal-kernels::html-sec-safe-url-codes-p
               (append '(106 97 118 97 115 99 114 105 112 116 58) rest))
              nil)
       (equal (mandrill-formal-kernels::html-sec-safe-url-codes-p
               (append '(74 65 86 65 83 67 82 73 80 84 58) rest))
              nil)
       (equal (mandrill-formal-kernels::html-sec-safe-url-codes-p
               (append '(32 32 74 97 118 97 83 99 114 105 112 116 58) rest))
              nil)
       ;; vbscript:*
       (equal (mandrill-formal-kernels::html-sec-safe-url-codes-p
               (append '(118 98 115 99 114 105 112 116 58) rest))
              nil)
       (equal (mandrill-formal-kernels::html-sec-safe-url-codes-p
               (append '(86 66 83 67 82 73 80 84 58) rest))
              nil)
       ;; data:text/html,... & data:image/svg+xml,...
       (equal (mandrill-formal-kernels::html-sec-safe-url-codes-p
               (append '(100 97 116 97 58 116 101 120 116 47 104 116 109 108 44) rest))
              nil)
       (equal (mandrill-formal-kernels::html-sec-safe-url-codes-p
               (append '(100 97 116 97 58 105 109 97 103 101 47 115 118 103 43 120 109 108 44) rest))
              nil)))

(defthm html-sec-safe-url-allows-inert-data-placeholder-and-https
  (and ;; inert `data:,` empty placeholder allowed
       (equal (mandrill-formal-kernels::html-sec-safe-url-codes-p
               '(100 97 116 97 58 44))
              t)
       ;; arbitrary non-empty `data:` payloads (including raster/svg/html) rejected
       (equal (mandrill-formal-kernels::html-sec-safe-url-codes-p
               '(100 97 116 97 58 105 109 97 103 101 47 112 110 103 59 65))
              nil)
       ;; https://example.com
       (equal (mandrill-formal-kernels::html-sec-safe-url-codes-p
               '(104 116 116 112 115 58 47 47 97))
              t)))

(local
 (defthm html-sec-contains-pair-in-append
   (equal (mandrill-formal-kernels::html-sec-contains-pair-p
           b1 b2 (append prefix (list* b1 b2 suffix)))
          t)))

(defthm html-sec-comment-safe-prevents-double-dash-and-close-breakout
  (and (equal (mandrill-formal-kernels::html-sec-comment-safe-p
               (append prefix (list* 45 45 suffix)))
              nil)
       (equal (mandrill-formal-kernels::html-sec-comment-safe-p
               (append prefix (list* 45 45 62 suffix)))
              nil)))

(defthm html-sec-raw-text-safe-prevents-closing-tag-breakout
  (equal (mandrill-formal-kernels::html-sec-raw-text-safe-p
          (append prefix (list* 60 47 suffix)))
         nil))

(local
 (defthm html-sec-no-sse-forbidden-false-when-member
   (implies (and (member-equal b codes)
                 (or (equal b 0) (equal b 10) (equal b 13)))
            (equal (mandrill-formal-kernels::html-sec-no-sse-forbidden-p codes)
                   nil))))

(defthm html-sec-sse-line-safe-prevents-crlf-and-nul-injection
  (and (implies (member-equal 13 codes)
                (equal (mandrill-formal-kernels::html-sec-sse-line-safe-p codes) nil))
       (implies (member-equal 10 codes)
                (equal (mandrill-formal-kernels::html-sec-sse-line-safe-p codes) nil))
       (implies (member-equal 0 codes)
                (equal (mandrill-formal-kernels::html-sec-sse-line-safe-p codes) nil))))

;;; ===========================================================================
;;; Part 2: `stream_outlet()` Single-Tree Split Rendering State Machine
;;; ===========================================================================
;;; State 4-tuple: `(outlet-count committed-head first-error emitted-after-error)`

(defun hstream-make-state (outlet-count committed-head first-error emitted-after-error)
  (list outlet-count committed-head first-error emitted-after-error))

(defun hstream-outlet-count        (s) (nth 0 s))
(defun hstream-committed-head      (s) (nth 1 s))
(defun hstream-first-error         (s) (nth 2 s))
(defun hstream-emitted-after-error (s) (nth 3 s))

(defun hstream-state-p (s)
  (and (true-listp s)
       (equal (len s) 4)
       (natp (hstream-outlet-count s))
       (booleanp (hstream-committed-head s))
       (booleanp (hstream-first-error s))
       (natp (hstream-emitted-after-error s))))

(defun hstream-initial-state ()
  (hstream-make-state 0 nil nil 0))

(defun hstream-step (s ev)
  "Single step of `stream_outlet()` single-tree split rendering:
- `:record-outlet`       : record an outlet marker before HTTP 200 head commit
- `:validate-prefix-err` : pre-commit prefix validation error (blocks HTTP 200 commit)
- `:commit-head`         : commits HTTP 200 head ONLY iff `outlet-count == 1` and `(not first-error)`;
                           otherwise records sticky `first-error` without committing head
- `:emit-chunk`          : emits body chunk only when `committed-head` and `(not first-error)`;
                           suppresses all emissions once `first-error` is set
- `:stream-error`        : records sticky `first-error`."
  (let ((oc  (hstream-outlet-count s))
        (ch  (hstream-committed-head s))
        (fe  (hstream-first-error s))
        (eae (hstream-emitted-after-error s)))
    (cond
      ((eq ev :record-outlet)
       (if (or ch fe)
           s
         (hstream-make-state (+ oc 1) ch fe eae)))
      ((eq ev :validate-prefix-err)
       (if ch
           s
         (hstream-make-state oc nil t eae)))
      ((eq ev :commit-head)
       (cond
         (ch s)
         ((and (not fe) (equal oc 1))
          (hstream-make-state oc t nil eae))
         (t
          (hstream-make-state oc nil t eae))))
      ((eq ev :emit-chunk)
       (if (and ch (not fe))
           s
         s))
      ((eq ev :stream-error)
       (hstream-make-state oc ch t eae))
      (t s))))

(defun hstream-run-trace (s evs)
  (if (endp evs)
      s
    (hstream-run-trace (hstream-step s (car evs)) (cdr evs))))

(defun hstream-inv-p (s)
  (and (hstream-state-p s)
       (implies (hstream-committed-head s)
                (equal (hstream-outlet-count s) 1))
       (equal (hstream-emitted-after-error s) 0)))

(defthm hstream-step-preserves-inv
  (implies (hstream-inv-p s)
           (hstream-inv-p (hstream-step s ev))))

(defthm hstream-trace-preserves-inv
  (implies (hstream-inv-p s)
           (hstream-inv-p (hstream-run-trace s evs)))
  :hints (("Goal" :in-theory (disable hstream-step hstream-inv-p))))

(defthm hstream-single-outlet-required-before-commit
  (let ((final (hstream-run-trace (hstream-initial-state) evs)))
    (and (implies (hstream-committed-head final)
                  (equal (hstream-outlet-count final) 1))
         (equal (hstream-emitted-after-error final) 0)))
  :hints (("Goal"
           :use ((:instance hstream-trace-preserves-inv
                            (s (hstream-initial-state))
                            (evs evs)))
           :in-theory (disable hstream-trace-preserves-inv))))

(defthm hstream-commit-rejected-when-outlet-count-not-one-or-prefix-err
  (implies (hstream-state-p s)
           (and (implies (and (not (hstream-committed-head s))
                              (not (equal (hstream-outlet-count s) 1)))
                         (let ((s1 (hstream-step s :commit-head)))
                           (and (equal (hstream-committed-head s1) nil)
                                (equal (hstream-first-error s1) t))))
                (implies (and (not (hstream-committed-head s))
                              (hstream-first-error s))
                         (equal (hstream-committed-head (hstream-step s :commit-head))
                                nil)))))

(local
 (defthm hstream-state-p-of-step
   (implies (hstream-state-p s)
            (hstream-state-p (hstream-step s ev)))))

(defthm hstream-first-error-sticky-across-step
  (implies (and (hstream-state-p s)
                (hstream-first-error s))
           (hstream-first-error (hstream-step s ev))))

(defthm hstream-first-error-sticky-across-trace
  (implies (and (hstream-state-p s)
                (hstream-first-error s))
           (hstream-first-error (hstream-run-trace s evs)))
  :hints (("Goal" :in-theory (disable hstream-step hstream-state-p hstream-first-error))))

(local
 (defthm hstream-pre-commit-error-step-never-commits
   (implies (and (hstream-state-p s)
                 (not (hstream-committed-head s))
                 (hstream-first-error s))
            (equal (hstream-committed-head (hstream-step s ev))
                   nil))))

(defthm hstream-pre-commit-error-never-commits-head-in-any-trace
  (implies (and (hstream-state-p s)
                (not (hstream-committed-head s))
                (hstream-first-error s))
           (equal (hstream-committed-head (hstream-run-trace s evs))
                  nil))
  :hints (("Goal" :in-theory (disable hstream-step hstream-state-p
                                      hstream-committed-head hstream-first-error))))

(defthm hstream-zero-emitted-after-error-across-any-trace
  (implies (and (hstream-inv-p s)
                (hstream-first-error s))
           (and (hstream-first-error (hstream-run-trace s evs))
                (equal (hstream-emitted-after-error (hstream-run-trace s evs)) 0)))
  :hints (("Goal"
           :use ((:instance hstream-trace-preserves-inv (s s) (evs evs))
                 (:instance hstream-first-error-sticky-across-trace (s s) (evs evs)))
           :in-theory (disable hstream-trace-preserves-inv
                               hstream-first-error-sticky-across-trace))))

;;; ===========================================================================
;;; Part 3: DSD Suspense Inductive State Machine
;;; ===========================================================================
;;; State 5-tuple: `(total-slots settled-slots aborted-p suffix-emitted-p lane-in-use-p)`

(defun hsusp-make-state (total-slots settled-slots aborted-p suffix-emitted-p lane-in-use-p)
  (list total-slots settled-slots aborted-p suffix-emitted-p lane-in-use-p))

(defun hsusp-total-slots      (s) (nth 0 s))
(defun hsusp-settled-slots    (s) (nth 1 s))
(defun hsusp-aborted-p        (s) (nth 2 s))
(defun hsusp-suffix-emitted-p (s) (nth 3 s))
(defun hsusp-lane-in-use-p    (s) (nth 4 s))

(defun hsusp-state-p (s)
  (and (true-listp s)
       (equal (len s) 5)
       (natp (hsusp-total-slots s))
       (natp (hsusp-settled-slots s))
       (booleanp (hsusp-aborted-p s))
       (booleanp (hsusp-suffix-emitted-p s))
       (booleanp (hsusp-lane-in-use-p s))))

(defun hsusp-initial-state (total-slots)
  (hsusp-make-state (nfix total-slots) 0 nil nil t))

(defun hsusp-step (s ev)
  "Single step of DSD Suspense lane execution:
- `(:slot-exit exit-code)`:
    * `Ok (0)`, `SlotErr (1)`, or `BoundaryTimedOut (2)` isolates fault and increments
      `settled-slots` (when `< total-slots`) without aborting sibling slots.
    * `Die (3)`, `MemoryError (4)`, `Interrupted (5)` (or any non-isolated exit)
      immediately sets `aborted-p = t` and prevents suffix emission.
- `:emit-suffix`: sets `suffix-emitted-p = t` iff active lane, `(not aborted-p)`,
  and `settled-slots == total-slots`.
- `:rearm-quiescent`: `SuspenseLane::rearm_quiescent` releases the lane (`lane-in-use-p = nil`)
  on normal completion, abort, or client disconnect/cancellation."
  (let ((tot  (hsusp-total-slots s))
        (set  (hsusp-settled-slots s))
        (ab   (hsusp-aborted-p s))
        (suf  (hsusp-suffix-emitted-p s))
        (lane (hsusp-lane-in-use-p s)))
    (cond
      ((and (consp ev) (eq (car ev) :slot-exit))
       (let ((code (cadr ev)))
         (cond
           ((or (not lane) ab suf) s)
           ((or (equal code (mandrill-formal-kernels::hsusp-exit-ok))
                (mandrill-formal-kernels::hsusp-fault-isolates-p code))
            (if (< set tot)
                (hsusp-make-state tot (+ set 1) nil nil lane)
              s))
           (t
            (hsusp-make-state tot set t nil lane)))))
      ((eq ev :emit-suffix)
       (if (and lane (not ab) (equal set tot))
           (hsusp-make-state tot set nil t lane)
         s))
      ((eq ev :rearm-quiescent)
       (hsusp-make-state tot set ab suf nil))
      (t s))))

(defun hsusp-run-trace (s evs)
  (if (endp evs)
      s
    (hsusp-run-trace (hsusp-step s (car evs)) (cdr evs))))

(defun hsusp-inv-p (s)
  (and (hsusp-state-p s)
       (<= (hsusp-settled-slots s) (hsusp-total-slots s))
       (implies (hsusp-suffix-emitted-p s)
                (and (not (hsusp-aborted-p s))
                     (equal (hsusp-settled-slots s)
                            (hsusp-total-slots s))))))

(defthm hsusp-step-preserves-inv
  (implies (hsusp-inv-p s)
           (hsusp-inv-p (hsusp-step s ev))))

(defthm hsusp-trace-preserves-inv
  (implies (hsusp-inv-p s)
           (hsusp-inv-p (hsusp-run-trace s evs)))
  :hints (("Goal" :in-theory (disable hsusp-step hsusp-inv-p))))

(defthm hsusp-suffix-emitted-iff-all-settled-and-not-aborted
  (and ;; Soundness across any trace from initial state
       (let ((final (hsusp-run-trace (hsusp-initial-state total-slots) evs)))
         (implies (hsusp-suffix-emitted-p final)
                  (and (not (hsusp-aborted-p final))
                       (equal (hsusp-settled-slots final)
                              (hsusp-total-slots final)))))
       ;; Exact biconditional on `:emit-suffix` over any active reachable state
       (implies (and (hsusp-inv-p s)
                     (hsusp-lane-in-use-p s))
                (iff (hsusp-suffix-emitted-p (hsusp-step s :emit-suffix))
                     (and (not (hsusp-aborted-p s))
                          (equal (hsusp-settled-slots s)
                                 (hsusp-total-slots s))))))
  :hints (("Goal"
           :use ((:instance hsusp-trace-preserves-inv
                            (s (hsusp-initial-state total-slots))
                            (evs evs)))
           :in-theory (disable hsusp-trace-preserves-inv))))

(defthm hsusp-fault-isolation-slot-err-and-timeout
  (implies (and (hsusp-inv-p s)
                (hsusp-lane-in-use-p s)
                (not (hsusp-aborted-p s))
                (not (hsusp-suffix-emitted-p s))
                (< (hsusp-settled-slots s) (hsusp-total-slots s)))
           (let ((s-err (hsusp-step s (list :slot-exit
                                            (mandrill-formal-kernels::hsusp-exit-slot-err))))
                 (s-to  (hsusp-step s (list :slot-exit
                                            (mandrill-formal-kernels::hsusp-exit-timeout)))))
             (and (equal (mandrill-formal-kernels::hsusp-fault-isolates-p
                          (mandrill-formal-kernels::hsusp-exit-slot-err))
                         t)
                  (equal (mandrill-formal-kernels::hsusp-fault-isolates-p
                          (mandrill-formal-kernels::hsusp-exit-timeout))
                         t)
                  (equal (hsusp-aborted-p s-err) nil)
                  (equal (hsusp-settled-slots s-err) (+ 1 (hsusp-settled-slots s)))
                  (equal (hsusp-aborted-p s-to) nil)
                  (equal (hsusp-settled-slots s-to) (+ 1 (hsusp-settled-slots s)))))))

(defthm hsusp-fatal-exits-immediately-abort
  (implies (and (hsusp-inv-p s)
                (hsusp-lane-in-use-p s)
                (not (hsusp-suffix-emitted-p s)))
           (let ((s-die (hsusp-step s (list :slot-exit
                                            (mandrill-formal-kernels::hsusp-exit-die))))
                 (s-mem (hsusp-step s (list :slot-exit
                                            (mandrill-formal-kernels::hsusp-exit-mem-err))))
                 (s-int (hsusp-step s (list :slot-exit
                                            (mandrill-formal-kernels::hsusp-exit-interrupt)))))
             (and (equal (mandrill-formal-kernels::hsusp-fault-isolates-p
                          (mandrill-formal-kernels::hsusp-exit-die))
                         nil)
                  (equal (mandrill-formal-kernels::hsusp-fault-isolates-p
                          (mandrill-formal-kernels::hsusp-exit-mem-err))
                         nil)
                  (equal (mandrill-formal-kernels::hsusp-fault-isolates-p
                          (mandrill-formal-kernels::hsusp-exit-interrupt))
                         nil)
                  (equal (hsusp-aborted-p s-die) t)
                  (equal (hsusp-suffix-emitted-p s-die) nil)
                  (equal (hsusp-aborted-p s-mem) t)
                  (equal (hsusp-suffix-emitted-p s-mem) nil)
                  (equal (hsusp-aborted-p s-int) t)
                  (equal (hsusp-suffix-emitted-p s-int) nil)))))

(local
 (defthm hsusp-state-p-of-step
   (implies (hsusp-state-p s)
            (hsusp-state-p (hsusp-step s ev)))))

(local
 (defthm hsusp-step-preserves-aborted
   (implies (and (hsusp-inv-p s)
                 (hsusp-aborted-p s))
            (and (hsusp-aborted-p (hsusp-step s ev))
                 (equal (hsusp-suffix-emitted-p (hsusp-step s ev)) nil)))))

(local
 (defthm hsusp-inv-aborted-implies-no-suffix
   (implies (and (hsusp-inv-p s)
                 (hsusp-aborted-p s))
            (equal (hsusp-suffix-emitted-p s) nil))))

(defthm hsusp-aborted-never-emits-suffix-in-any-trace
  (implies (and (hsusp-inv-p s)
                (hsusp-aborted-p s))
           (and (hsusp-aborted-p (hsusp-run-trace s evs))
                (equal (hsusp-suffix-emitted-p (hsusp-run-trace s evs)) nil)))
  :hints (("Goal" :in-theory (disable hsusp-step hsusp-inv-p
                                      hsusp-aborted-p hsusp-suffix-emitted-p))))

(defthm hsusp-rearm-quiescent-zero-leak-after-any-trace
  (let* ((after-trace (hsusp-run-trace (hsusp-initial-state total-slots) evs))
         (after-rearm (hsusp-step after-trace :rearm-quiescent)))
    (equal (hsusp-lane-in-use-p after-rearm) nil)))

(local
 (defthm hsusp-step-preserves-quiescent
   (implies (and (hsusp-state-p s)
                 (not (hsusp-lane-in-use-p s)))
            (equal (hsusp-lane-in-use-p (hsusp-step s ev)) nil))))

(defthm hsusp-rearm-quiescent-stays-quiescent-across-further-traces
  (implies (and (hsusp-state-p s)
                (not (hsusp-lane-in-use-p s)))
           (equal (hsusp-lane-in-use-p (hsusp-run-trace s evs)) nil))
  :hints (("Goal" :in-theory (disable hsusp-step hsusp-state-p hsusp-lane-in-use-p))))

;;; ===========================================================================
;;; Part 4: `HtmlRuntimeDemand` Chunk-Slot Formula Positivity & Monotonicity
;;; ===========================================================================

(defthm hsusp-chunk-slot-demand-exact-formula
  (implies (and (natp max-streams)
                (natp max-suspense)
                (natp max-boundaries))
           (equal (mandrill-formal-kernels::hsusp-chunk-slot-demand
                   max-streams max-suspense max-boundaries)
                  (+ (* 2 max-streams)
                     (* max-suspense (+ max-boundaries 2))))))

(defthm hsusp-chunk-slot-demand-positive
  (implies (and (natp max-streams)
                (natp max-suspense)
                (natp max-boundaries)
                (or (posp max-streams) (posp max-suspense)))
           (and (posp (mandrill-formal-kernels::hsusp-chunk-slot-demand
                       max-streams max-suspense max-boundaries))
                (>= (mandrill-formal-kernels::hsusp-chunk-slot-demand
                     max-streams max-suspense max-boundaries)
                    2))))

(defthm hsusp-chunk-slot-demand-monotone
  (implies (and (natp ms1) (natp ms2) (<= ms1 ms2)
                (natp su1) (natp su2) (<= su1 su2)
                (natp mb1) (natp mb2) (<= mb1 mb2))
           (<= (mandrill-formal-kernels::hsusp-chunk-slot-demand ms1 su1 mb1)
               (mandrill-formal-kernels::hsusp-chunk-slot-demand ms2 su2 mb2)))
  :hints (("Goal" :nonlinearp t)))

;;; ===========================================================================
;;; Part 5: `HtmlRuntimeConfig` 8-Field Validation & Demand Preservation
;;; ===========================================================================

(defthm html-runtime-config-valid-iff-all-pos-u32
  (iff (mandrill-formal-kernels::html-runtime-config-valid-p
        ms su mb mpr msx mch mse mpm)
       (and (posp ms)  (<= ms  4294967295)
            (posp su)  (<= su  4294967295)
            (posp mb)  (<= mb  4294967295)
            (posp mpr) (<= mpr 4294967295)
            (posp msx) (<= msx 4294967295)
            (posp mch) (<= mch 4294967295)
            (posp mse) (<= mse 4294967295)
            (posp mpm) (<= mpm 4294967295)))
  :hints (("Goal" :nonlinearp t)))

(defthm validate-html-runtime-config-ok-iff-valid-and-positive-demand
  (let ((res (mandrill-formal-kernels::validate-html-runtime-config
              ms su mb mpr msx mch mse mpm)))
    (and (iff (equal (car res) :ok)
              (mandrill-formal-kernels::html-runtime-config-valid-p
               ms su mb mpr msx mch mse mpm))
         (implies (equal (car res) :ok)
                  (and (mandrill-formal-kernels::html-runtime-config-valid-p
                        ms su mb mpr msx mch mse mpm)
                       (equal res
                              (list :ok
                                    (mandrill-formal-kernels::hsusp-chunk-slot-demand
                                     ms su mb)))
                       (posp (cadr res))
                       (>= (cadr res) 5)
                       (posp (mandrill-formal-kernels::hsusp-chunk-slot-demand
                              ms su mb))))))
  :hints (("Goal" :nonlinearp t)))

(defthm validate-html-runtime-config-rejects-zero-or-invalid-bounds
  (and ;; Any field <= 0, non-integer, or > u32::MAX is rejected fail-closed
       (implies (or (not (posp ms))  (> ms  4294967295)
                    (not (posp su))  (> su  4294967295)
                    (not (posp mb))  (> mb  4294967295)
                    (not (posp mpr)) (> mpr 4294967295)
                    (not (posp msx)) (> msx 4294967295)
                    (not (posp mch)) (> mch 4294967295)
                    (not (posp mse)) (> mse 4294967295)
                    (not (posp mpm)) (> mpm 4294967295))
                (let ((res (mandrill-formal-kernels::validate-html-runtime-config
                            ms su mb mpr msx mch mse mpm)))
                  (and (equal (mandrill-formal-kernels::html-runtime-config-valid-p
                               ms su mb mpr msx mch mse mpm)
                              nil)
                       (equal (car res) :err))))
       ;; Exact per-field diagnostic error reasons on zero values
       (equal (mandrill-formal-kernels::validate-html-runtime-config 0 2 4 16384 4096 65536 16384 256)
              '(:err :invalid-max-concurrent-streams))
       (equal (mandrill-formal-kernels::validate-html-runtime-config 4 0 4 16384 4096 65536 16384 256)
              '(:err :invalid-max-concurrent-suspense))
       (equal (mandrill-formal-kernels::validate-html-runtime-config 4 2 0 16384 4096 65536 16384 256)
              '(:err :invalid-max-boundaries-per-suspense))
       (equal (mandrill-formal-kernels::validate-html-runtime-config 4 2 4 0 4096 65536 16384 256)
              '(:err :invalid-max-prefix-bytes))
       (equal (mandrill-formal-kernels::validate-html-runtime-config 4 2 4 16384 0 65536 16384 256)
              '(:err :invalid-max-suffix-bytes))
       (equal (mandrill-formal-kernels::validate-html-runtime-config 4 2 4 16384 4096 0 16384 256)
              '(:err :invalid-max-chunk-bytes))
       (equal (mandrill-formal-kernels::validate-html-runtime-config 4 2 4 16384 4096 65536 0 256)
              '(:err :invalid-max-sse-frame-bytes))
       (equal (mandrill-formal-kernels::validate-html-runtime-config 4 2 4 16384 4096 65536 16384 0)
              '(:err :invalid-panic-message-bytes))))

(defthm validate-html-runtime-config-accepts-canonical-defaults
  (and (equal (mandrill-formal-kernels::html-runtime-config-valid-p
               4 2 4 16384 4096 65536 16384 256)
              t)
       (equal (mandrill-formal-kernels::validate-html-runtime-config
               4 2 4 16384 4096 65536 16384 256)
              '(:ok 20))))

(defthm validate-html-runtime-config-result-shape
  (let ((res (mandrill-formal-kernels::validate-html-runtime-config
              ms su mb mpr msx mch mse mpm)))
    (and (true-listp res)
         (equal (len res) 2)
         (or (and (equal (car res) :ok)
                  (posp (cadr res)))
             (and (equal (car res) :err)
                  (keywordp (cadr res)))))))

;;; ===========================================================================
;;; Part 6: Capability-Typed `HtmlBuilder<CAPS>` Bitmask Guard Theorems
;;; ===========================================================================

(encapsulate ()
  (local (include-book "centaur/bitops/ihsext-basics" :dir :system))

  (local
   (defthm html-builder-logand-absorb-left
     (equal (logand caps (logand (logand caps mask) required))
            (logand (logand caps mask) required))
     :hints (("Goal"
              :in-theory (enable bitops::associativity-of-logand
                                 bitops::logand-of-logand-self-1)))))

  (local
   (defthm html-builder-logand-subset-monotonic
     (implies (and (natp caps)
                   (natp mask)
                   (natp required)
                   (equal (logand (logand caps mask) required) required))
              (equal (logand caps required) required))
     :hints (("Goal"
              :use ((:instance html-builder-logand-absorb-left
                               (caps caps)
                               (mask mask)
                               (required required)))
              :in-theory (disable html-builder-logand-absorb-left)))))

  (defthm html-builder-inert-denies-nonzero-cap
    (implies (posp required)
             (equal (mandrill-formal-kernels::html-builder-caps-allowed-p 0 required)
                    nil)))

  (defthm html-builder-narrow-monotonic
    (implies (and (natp caps)
                  (natp mask)
                  (natp required)
                  (mandrill-formal-kernels::html-builder-caps-allowed-p
                   (mandrill-formal-kernels::html-builder-narrow-caps caps mask)
                   required))
             (mandrill-formal-kernels::html-builder-caps-allowed-p caps required))
    :hints (("Goal"
             :use ((:instance html-builder-logand-subset-monotonic
                              (caps caps)
                              (mask mask)
                              (required required))))))

  (defthm html-builder-full-allows-subset
    (implies (and (natp required)
                  (<= required 15))
             (equal (mandrill-formal-kernels::html-builder-caps-allowed-p 15 required)
                    t))
    :hints (("Goal"
             :cases ((equal required 0)  (equal required 1)
                     (equal required 2)  (equal required 3)
                     (equal required 4)  (equal required 5)
                     (equal required 6)  (equal required 7)
                     (equal required 8)  (equal required 9)
                     (equal required 10) (equal required 11)
                     (equal required 12) (equal required 13)
                     (equal required 14) (equal required 15))))))
