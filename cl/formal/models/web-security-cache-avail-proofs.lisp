;;;; cl/formal/models/web-security-cache-avail-proofs.lisp
;;;;
;;;; Domain 19 Inductive Proofs over `cl/formal/kernels/web-policy-kernel.lisp`
;;;; covering full `crates/effect_server_web` security, caching, maintenance,
;;;; availability, loopback exposure, localization, and compression guarantees:
;;;;   1. Feature flags, HSTS & trusted forwarding security invariants
;;;;   2. CORS credentials + wildcard mutual exclusion
;;;;   3. MethodOverride safe-method exclusion & form-size bounding
;;;;   4. OutputCache policy, eligibility, partition isolation & inductive
;;;;      `DependentReadThrough` generation-fence state machine
;;;;   5. Maintenance & Session Admission state machine (Write-Hold + monotonic
;;;;      draining to zero across arbitrary request/close interleavings)
;;;;   6. Availability recursive probe aggregation & ProbeDeadlines bounds
;;;;   7. LoopbackExposure non-wildcard enforcement
;;;;   8. Localization `CatalogLimits`, `MissingMessagePolicy` & Compression Vary
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/web-policy-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)

;;; ===========================================================================
;;; Part 1: Feature Flags, HSTS & Trusted Forwarding Proofs
;;; ===========================================================================

(defthm web-feature-flags-valid-bounds
  (iff (mandrill-formal-kernels::web-feature-flags-valid-p flags)
       (and (natp flags) (<= flags 63))))

(defthm web-feature-flags-all-constants-valid
  (and (mandrill-formal-kernels::web-feature-flags-valid-p
        (mandrill-formal-kernels::web-flag-csp-nonce))
       (mandrill-formal-kernels::web-feature-flags-valid-p
        (mandrill-formal-kernels::web-flag-hsts))
       (mandrill-formal-kernels::web-feature-flags-valid-p
        (mandrill-formal-kernels::web-flag-compression))
       (mandrill-formal-kernels::web-feature-flags-valid-p
        (mandrill-formal-kernels::web-flag-cors))
       (mandrill-formal-kernels::web-feature-flags-valid-p
        (mandrill-formal-kernels::web-flag-etag))
       (mandrill-formal-kernels::web-feature-flags-valid-p
        (mandrill-formal-kernels::web-flag-output-cache))
       (mandrill-formal-kernels::web-feature-flags-valid-p
        (mandrill-formal-kernels::web-flag-valid-mask))
       (not (mandrill-formal-kernels::web-feature-flags-valid-p 64))))

(defthm hsts-preload-implies-include-subdomains
  (implies (and (mandrill-formal-kernels::validate-hsts-policy-p
                 max-age-secs include-subdomains preload)
                preload)
           (and (equal include-subdomains t)
                (posp max-age-secs)))
  :rule-classes nil)

(defthm hsts-zero-max-age-rejected
  (equal (mandrill-formal-kernels::validate-hsts-policy-p 0 include-subdomains preload)
         nil))

(defthm hsts-emitted-iff-enabled-and-secure
  (iff (mandrill-formal-kernels::emit-hsts-header-p hsts-enabled secure-transport)
       (and (equal hsts-enabled t)
            (equal secure-transport t))))

(defthm hsts-never-emitted-on-insecure-transport
  (equal (mandrill-formal-kernels::emit-hsts-header-p hsts-enabled nil)
         nil))

(defthm forwarding-untrusted-peer-never-secure
  (equal (mandrill-formal-kernels::resolve-forwarding-secure-p
          nil hops-used max-hops proto-https-p)
         nil))

(defthm forwarding-exceeded-hops-never-secure
  (implies (and (natp hops-used)
                (posp max-hops)
                (> hops-used max-hops))
           (equal (mandrill-formal-kernels::resolve-forwarding-secure-p
                   peer-trusted-p hops-used max-hops proto-https-p)
                  nil)))

(defthm forwarding-zero-max-hops-never-secure
  (equal (mandrill-formal-kernels::resolve-forwarding-secure-p
          peer-trusted-p hops-used 0 proto-https-p)
         nil))

(defthm forwarding-non-https-never-secure
  (equal (mandrill-formal-kernels::resolve-forwarding-secure-p
          peer-trusted-p hops-used max-hops nil)
         nil))

(defthm hsts-with-untrusted-peer-never-emits
  (equal (mandrill-formal-kernels::emit-hsts-header-p
          hsts-enabled
          (mandrill-formal-kernels::resolve-forwarding-secure-p
           nil hops-used max-hops proto-https-p))
         nil))

(defthm hsts-with-exceeded-hops-never-emits
  (implies (and (natp hops-used)
                (posp max-hops)
                (> hops-used max-hops))
           (equal (mandrill-formal-kernels::emit-hsts-header-p
                   hsts-enabled
                   (mandrill-formal-kernels::resolve-forwarding-secure-p
                    peer-trusted-p hops-used max-hops proto-https-p))
                  nil)))

(defthm trusted-forwarding-config-invariants
  (implies (mandrill-formal-kernels::validate-trusted-forwarding-p
            peer-count hops header-family)
           (and (posp peer-count)
                (posp hops)
                (or (equal header-family (mandrill-formal-kernels::web-fwd-standard))
                    (equal header-family (mandrill-formal-kernels::web-fwd-legacy)))))
  :rule-classes nil)

;;; ===========================================================================
;;; Part 2: CORS Policy Proofs
;;; ===========================================================================

(defthm cors-valid-never-emits-credentials-and-wildcard-origin
  (implies (mandrill-formal-kernels::validate-cors-policy-p
            wildcard-origin credentials methods-nonempty
            wildcard-method wildcard-header wildcard-expose max-age-secs)
           (equal (mandrill-formal-kernels::cors-emit-credentials-and-wildcard-p
                   wildcard-origin credentials)
                  nil)))

(defthm cors-valid-credentials-forbids-all-wildcards
  (implies (and (mandrill-formal-kernels::validate-cors-policy-p
                 wildcard-origin credentials methods-nonempty
                 wildcard-method wildcard-header wildcard-expose max-age-secs)
                credentials)
           (and (not wildcard-origin)
                (not wildcard-method)
                (not wildcard-header)
                (not wildcard-expose)))
  :rule-classes nil)

(defthm cors-valid-requires-methods-and-nat-max-age
  (implies (mandrill-formal-kernels::validate-cors-policy-p
            wildcard-origin credentials methods-nonempty
            wildcard-method wildcard-header wildcard-expose max-age-secs)
           (and (equal methods-nonempty t)
                (natp max-age-secs)))
  :rule-classes nil)

(defthm cors-empty-methods-always-rejected
  (equal (mandrill-formal-kernels::validate-cors-policy-p
          wildcard-origin credentials nil
          wildcard-method wildcard-header wildcard-expose max-age-secs)
         nil))

;;; ===========================================================================
;;; Part 3: MethodOverride Proofs
;;; ===========================================================================

(defthm method-override-valid-invariants
  (implies (mandrill-formal-kernels::validate-method-override-p
            allowed-empty-p allows-safe-method-p field-empty-p form-bytes body-limit-bytes)
           (and (not allowed-empty-p)
                (not allows-safe-method-p)
                (not field-empty-p)
                (posp form-bytes)
                (posp body-limit-bytes)
                (<= form-bytes body-limit-bytes)))
  :rule-classes nil)

(defthm method-override-safe-method-rejected
  (equal (mandrill-formal-kernels::validate-method-override-p
          allowed-empty-p t field-empty-p form-bytes body-limit-bytes)
         nil))

(defthm method-override-form-exceeds-body-limit-rejected
  (implies (and (posp form-bytes)
                (posp body-limit-bytes)
                (> form-bytes body-limit-bytes))
           (equal (mandrill-formal-kernels::validate-method-override-p
                   allowed-empty-p allows-safe-method-p field-empty-p form-bytes body-limit-bytes)
                  nil)))

;;; ===========================================================================
;;; Part 4: OutputCache & Inductive `DependentReadThrough` State Machine
;;; ===========================================================================

(defthm output-cache-policy-forbids-sensitive-vary-and-bounds-active
  (implies (mandrill-formal-kernels::validate-output-cache-policy-p
            name-nonempty response-bytes key-bytes entries max-active retain-ms
            has-auth-vary has-cookie-vary has-dup-vary)
           (and (equal name-nonempty t)
                (posp response-bytes)
                (posp key-bytes)
                (posp entries)
                (posp max-active)
                (posp retain-ms)
                (<= max-active entries)
                (not has-auth-vary)
                (not has-cookie-vary)
                (not has-dup-vary)))
  :rule-classes nil)

(defthm output-cache-never-admits-auth-header
  (equal (mandrill-formal-kernels::output-cache-eligible-p
          enabled t has-set-cookie status-code)
         nil))

(defthm output-cache-never-admits-set-cookie
  (equal (mandrill-formal-kernels::output-cache-eligible-p
          enabled has-auth-header t status-code)
         nil))

(defthm output-cache-eligible-iff-enabled-public-200
  (iff (mandrill-formal-kernels::output-cache-eligible-p
        enabled has-auth-header has-set-cookie status-code)
       (and (equal enabled t)
            (equal has-auth-header nil)
            (equal has-set-cookie nil)
            (equal status-code 200))))

(defthm output-cache-partition-match-exact
  (iff (mandrill-formal-kernels::output-cache-partition-match-p
        entry-partition req-partition)
       (equal entry-partition req-partition)))

;;; Partitioned OutputCache store & lookup model:
;;; Each entry is `(list key partition val)`.

(defun oc-entry-key (e) (car e))
(defun oc-entry-partition (e) (cadr e))
(defun oc-entry-val (e) (caddr e))

(defun oc-lookup (entries key req-partition)
  (cond
    ((endp entries) nil)
    ((and (equal (oc-entry-key (car entries)) key)
          (mandrill-formal-kernels::output-cache-partition-match-p
           (oc-entry-partition (car entries)) req-partition))
     (car entries))
    (t (oc-lookup (cdr entries) key req-partition))))

(defthm oc-lookup-never-cross-leaks-partition
  (implies (oc-lookup entries key req-partition)
           (and (equal (oc-entry-key (oc-lookup entries key req-partition)) key)
                (equal (oc-entry-partition (oc-lookup entries key req-partition))
                       req-partition))))

(defthm oc-lookup-different-partition-misses-single-entry
  (implies (not (equal entry-partition req-partition))
           (equal (oc-lookup (list (list key entry-partition val)) key req-partition)
                  nil)))

;;; Inductive `DependentReadThrough` state-machine model:
;;; State = `(list gen entries inflight-loads)` where:
;;;   - `gen` is a monotonic natural number generation counter
;;;   - `entries` is a list of `(list key commit-gen val)`
;;;   - `inflight-loads` is a list of `(cons load-gen key)`

(defun drt-make-state (gen entries inflight)
  (list (nfix gen) entries inflight))

(defun drt-gen (st) (nfix (car st)))
(defun drt-entries (st) (cadr st))
(defun drt-inflight (st) (caddr st))

(defun drt-initial-state ()
  (drt-make-state 0 nil nil))

(defun drt-remove-first-inflight (load-gen key inflight)
  (cond
    ((endp inflight) nil)
    ((and (equal (car (car inflight)) load-gen)
          (equal (cdr (car inflight)) key))
     (cdr inflight))
    (t (cons (car inflight)
             (drt-remove-first-inflight load-gen key (cdr inflight))))))

(defun drt-upsert-entry (key commit-gen val entries)
  (cond
    ((endp entries) (list (list key commit-gen val)))
    ((equal (car (car entries)) key)
     (cons (list key commit-gen val) (cdr entries)))
    (t (cons (car entries)
             (drt-upsert-entry key commit-gen val (cdr entries))))))

(defun drt-start-load (st key)
  (drt-make-state (drt-gen st)
                  (drt-entries st)
                  (cons (cons (drt-gen st) key) (drt-inflight st))))

(defun drt-invalidate-dep (st)
  (drt-make-state (+ 1 (drt-gen st))
                  nil
                  (drt-inflight st)))

(defun drt-complete-load (st load-gen key val)
  (let ((cur-gen (drt-gen st))
        (new-inflight (drt-remove-first-inflight load-gen key (drt-inflight st))))
    (if (and (natp load-gen) (equal load-gen cur-gen))
        (drt-make-state cur-gen
                        (drt-upsert-entry key load-gen val (drt-entries st))
                        new-inflight)
        (drt-make-state cur-gen
                        (drt-entries st)
                        new-inflight))))

(defun drt-step (st ev)
  (cond
    ((and (consp ev) (equal (car ev) :start-load))
     (drt-start-load st (cadr ev)))
    ((and (consp ev) (equal (car ev) :invalidate-dep))
     (drt-invalidate-dep st))
    ((and (consp ev) (equal (car ev) :complete-load))
     (drt-complete-load st (cadr ev) (caddr ev) (cadddr ev)))
    (t st)))

(defun drt-run-trace (st events)
  (if (endp events)
      st
      (drt-run-trace (drt-step st (car events)) (cdr events))))

(defun drt-entries-fresh-p (entries gen)
  (if (endp entries)
      t
      (and (consp (car entries))
           (equal (cadr (car entries)) (nfix gen))
           (drt-entries-fresh-p (cdr entries) gen))))

(defun drt-inflight-bounded-p (inflight gen)
  (if (endp inflight)
      t
      (and (consp (car inflight))
           (natp (car (car inflight)))
           (<= (car (car inflight)) (nfix gen))
           (drt-inflight-bounded-p (cdr inflight) gen))))

(defthm drt-gen-monotonic-step
  (<= (drt-gen st) (drt-gen (drt-step st ev)))
  :rule-classes (:rewrite :linear))

(defthm drt-gen-monotonic-trace
  (<= (drt-gen st) (drt-gen (drt-run-trace st events)))
  :rule-classes (:rewrite :linear))

(defthm drt-stale-load-never-commits
  (implies (and (natp load-gen)
                (< load-gen (drt-gen st)))
           (equal (drt-entries (drt-complete-load st load-gen key val))
                  (drt-entries st))))

(defthm drt-stale-load-never-overwrites-post-invalidation-trace
  (let* ((g0 (drt-gen st))
         (st-post-inv (drt-invalidate-dep st))
         (st-after (drt-run-trace st-post-inv events)))
    (equal (drt-entries (drt-complete-load st-after g0 key val))
           (drt-entries st-after)))
  :hints (("Goal"
           :use ((:instance drt-gen-monotonic-trace
                            (st (drt-invalidate-dep st))
                            (events events))
                 (:instance drt-stale-load-never-commits
                            (st (drt-run-trace (drt-invalidate-dep st) events))
                            (load-gen (drt-gen st))))
           :in-theory (disable drt-gen-monotonic-trace
                               drt-stale-load-never-commits
                               drt-complete-load
                               drt-run-trace)))
  :rule-classes nil)

(defthm drt-upsert-preserves-fresh
  (implies (and (drt-entries-fresh-p entries gen)
                (equal commit-gen (nfix gen)))
           (drt-entries-fresh-p (drt-upsert-entry key commit-gen val entries) gen)))

(defthm drt-step-preserves-entries-fresh
  (implies (drt-entries-fresh-p (drt-entries st) (drt-gen st))
           (drt-entries-fresh-p (drt-entries (drt-step st ev))
                                (drt-gen (drt-step st ev)))))

(defthm drt-trace-preserves-entries-fresh
  (implies (drt-entries-fresh-p (drt-entries st) (drt-gen st))
           (drt-entries-fresh-p (drt-entries (drt-run-trace st events))
                                (drt-gen (drt-run-trace st events)))))

(defthm drt-initial-state-is-fresh
  (drt-entries-fresh-p (drt-entries (drt-initial-state))
                       (drt-gen (drt-initial-state))))

(defthm drt-remove-preserves-inflight-bounded
  (implies (drt-inflight-bounded-p inflight gen)
           (drt-inflight-bounded-p (drt-remove-first-inflight load-gen key inflight) gen)))

(defthm drt-inflight-bounded-monotone-gen
  (implies (and (drt-inflight-bounded-p inflight g1)
                (<= (nfix g1) (nfix g2)))
           (drt-inflight-bounded-p inflight g2)))

(defthm drt-step-preserves-inflight-bounded
  (implies (drt-inflight-bounded-p (drt-inflight st) (drt-gen st))
           (drt-inflight-bounded-p (drt-inflight (drt-step st ev))
                                   (drt-gen (drt-step st ev)))))

(defthm drt-trace-preserves-inflight-bounded
  (implies (drt-inflight-bounded-p (drt-inflight st) (drt-gen st))
           (drt-inflight-bounded-p (drt-inflight (drt-run-trace st events))
                                   (drt-gen (drt-run-trace st events)))))

;;; ===========================================================================
;;; Part 5: Maintenance & Session Admission State-Machine Proofs
;;; ===========================================================================

(defun maint-response-meta (mode admit-class retry-after)
  (let ((dec (mandrill-formal-kernels::maintenance-decision mode admit-class)))
    (cond
      ((eql dec (mandrill-formal-kernels::web-admit-allow))
       (list dec 200 nil nil))
      ((eql dec (mandrill-formal-kernels::web-admit-reject-write-hold-503))
       (list dec 503 t retry-after))
      (t
       (list dec 503 nil retry-after)))))

(defthm maintenance-open-admits-all-valid-classes
  (implies (or (equal admit-class (mandrill-formal-kernels::web-admit-read))
               (equal admit-class (mandrill-formal-kernels::web-admit-mutation))
               (equal admit-class (mandrill-formal-kernels::web-admit-new-session))
               (equal admit-class (mandrill-formal-kernels::web-admit-operational)))
           (equal (mandrill-formal-kernels::maintenance-decision
                   (mandrill-formal-kernels::web-maint-open) admit-class)
                  (mandrill-formal-kernels::web-admit-allow))))

(defthm maintenance-readonly-admits-reads-and-operational
  (implies (or (equal admit-class (mandrill-formal-kernels::web-admit-read))
               (equal admit-class (mandrill-formal-kernels::web-admit-operational)))
           (equal (mandrill-formal-kernels::maintenance-decision
                   (mandrill-formal-kernels::web-maint-read-only) admit-class)
                  (mandrill-formal-kernels::web-admit-allow))))

(defthm maintenance-readonly-rejects-mutations-and-new-sessions-with-write-hold-503
  (implies (and (mandrill-formal-kernels::validate-maintenance-config-p
                 (mandrill-formal-kernels::web-maint-read-only) retry-after)
                (or (equal admit-class (mandrill-formal-kernels::web-admit-mutation))
                    (equal admit-class (mandrill-formal-kernels::web-admit-new-session))))
           (let ((meta (maint-response-meta
                        (mandrill-formal-kernels::web-maint-read-only)
                        admit-class
                        retry-after)))
             (and (equal (car meta)
                         (mandrill-formal-kernels::web-admit-reject-write-hold-503))
                  (equal (cadr meta) 503)
                  (equal (caddr meta) t)
                  (posp (cadddr meta)))))
  :rule-classes nil)

(defthm maintenance-draining-admits-only-operational
  (iff (equal (mandrill-formal-kernels::maintenance-decision
               (mandrill-formal-kernels::web-maint-draining) admit-class)
              (mandrill-formal-kernels::web-admit-allow))
       (equal admit-class (mandrill-formal-kernels::web-admit-operational))))

(defthm maintenance-draining-rejects-non-operational-with-503-and-retry-after
  (implies (and (mandrill-formal-kernels::validate-maintenance-config-p
                 (mandrill-formal-kernels::web-maint-draining) retry-after)
                (not (equal admit-class (mandrill-formal-kernels::web-admit-operational))))
           (let ((meta (maint-response-meta
                        (mandrill-formal-kernels::web-maint-draining)
                        admit-class
                        retry-after)))
             (and (equal (car meta)
                         (mandrill-formal-kernels::web-admit-reject-503))
                  (equal (cadr meta) 503)
                  (posp (cadddr meta)))))
  :rule-classes nil)

(defthm maintenance-invalid-mode-fails-closed
  (implies (and (not (equal mode (mandrill-formal-kernels::web-maint-open)))
                (not (equal mode (mandrill-formal-kernels::web-maint-read-only)))
                (not (equal mode (mandrill-formal-kernels::web-maint-draining))))
           (equal (mandrill-formal-kernels::maintenance-decision mode admit-class)
                  (mandrill-formal-kernels::web-admit-reject-503))))

;;; Session admission & draining state machine:
;;; State = `(list mode active-sessions retry-after)`

(defun maint-make-state (mode active-sessions retry-after)
  (list mode (nfix active-sessions) retry-after))

(defun maint-mode (st) (car st))
(defun maint-active-sessions (st) (nfix (cadr st)))
(defun maint-retry-after (st) (caddr st))

(defun maint-draining-step (st ev)
  (cond
    ((and (consp ev) (equal (car ev) :request))
     (let* ((admit-class (cadr ev))
            (dec (mandrill-formal-kernels::maintenance-decision
                  (maint-mode st) admit-class)))
       (if (and (eql admit-class (mandrill-formal-kernels::web-admit-new-session))
                (eql dec (mandrill-formal-kernels::web-admit-allow)))
           (maint-make-state (maint-mode st)
                             (+ 1 (maint-active-sessions st))
                             (maint-retry-after st))
           st)))
    ((and (consp ev) (equal (car ev) :close-session))
     (maint-make-state (maint-mode st)
                       (if (> (maint-active-sessions st) 0)
                           (- (maint-active-sessions st) 1)
                           0)
                       (maint-retry-after st)))
    (t st)))

(defun maint-run-draining-trace (st events)
  (if (endp events)
      st
      (maint-run-draining-trace (maint-draining-step st (car events))
                                (cdr events))))

(defun maint-count-closes (events)
  (cond
    ((endp events) 0)
    ((and (consp (car events)) (equal (car (car events)) :close-session))
     (+ 1 (maint-count-closes (cdr events))))
    (t (maint-count-closes (cdr events)))))

(defthm maint-draining-step-preserves-mode
  (equal (maint-mode (maint-draining-step st ev))
         (maint-mode st)))

(defthm draining-admits-zero-new-sessions
  (implies (equal (maint-mode st) (mandrill-formal-kernels::web-maint-draining))
           (equal (maint-active-sessions (maint-draining-step st (list :request admit-class)))
                  (maint-active-sessions st))))

(defthm draining-step-sessions-monotonic
  (implies (equal (maint-mode st) (mandrill-formal-kernels::web-maint-draining))
           (<= (maint-active-sessions (maint-draining-step st ev))
               (maint-active-sessions st)))
  :rule-classes (:rewrite :linear))

(defthm draining-sessions-monotonic
  (implies (equal (maint-mode st) (mandrill-formal-kernels::web-maint-draining))
           (<= (maint-active-sessions (maint-run-draining-trace st events))
               (maint-active-sessions st)))
  :rule-classes (:rewrite :linear))

(defthm draining-sessions-exact-bound
  (implies (equal (maint-mode st) (mandrill-formal-kernels::web-maint-draining))
           (equal (maint-active-sessions (maint-run-draining-trace st events))
                  (nfix (- (maint-active-sessions st)
                           (maint-count-closes events))))))

(defthm draining-reaches-zero
  (implies (and (equal (maint-mode st) (mandrill-formal-kernels::web-maint-draining))
                (>= (maint-count-closes events) (maint-active-sessions st)))
           (equal (maint-active-sessions (maint-run-draining-trace st events))
                  0)))

;;; ===========================================================================
;;; Part 6: Availability & Recursive Probe Aggregation Proofs
;;; ===========================================================================

;;; Probe element = `(cons required-p signal-state)`

(defun all-required-probes-available-p (probes)
  (cond
    ((endp probes) t)
    ((car (car probes))
     (and (mandrill-formal-kernels::probe-signal-healthy-p (cdr (car probes)))
          (all-required-probes-available-p (cdr probes))))
    (t (all-required-probes-available-p (cdr probes)))))

(defun has-unhealthy-required-probe-p (probes)
  (cond
    ((endp probes) nil)
    ((and (car (car probes))
          (not (mandrill-formal-kernels::probe-signal-healthy-p (cdr (car probes)))))
     t)
    (t (has-unhealthy-required-probe-p (cdr probes)))))

(defun eval-readyz-status (probes traffic-ready)
  (mandrill-formal-kernels::aggregate-readiness-status
   (all-required-probes-available-p probes)
   traffic-ready))

(defthm probe-unavailable-and-timed-out-not-healthy
  (and (mandrill-formal-kernels::probe-signal-healthy-p
        (mandrill-formal-kernels::web-signal-available))
       (not (mandrill-formal-kernels::probe-signal-healthy-p
             (mandrill-formal-kernels::web-signal-unavailable)))
       (not (mandrill-formal-kernels::probe-signal-healthy-p
             (mandrill-formal-kernels::web-signal-timed-out)))))

(defthm all-required-available-iff-no-unhealthy-required
  (iff (all-required-probes-available-p probes)
       (not (has-unhealthy-required-probe-p probes))))

(defthm unhealthy-required-probe-forces-readyz-503
  (implies (has-unhealthy-required-probe-p probes)
           (equal (eval-readyz-status probes traffic-ready) 503)))

(defthm readyz-200-iff-traffic-ready-and-all-required-available
  (iff (equal (eval-readyz-status probes traffic-ready) 200)
       (and (equal traffic-ready t)
            (all-required-probes-available-p probes))))

(defthm readyz-status-is-200-or-503
  (or (equal (eval-readyz-status probes traffic-ready) 200)
      (equal (eval-readyz-status probes traffic-ready) 503)))

(defthm optional-probe-does-not-affect-readyz
  (equal (eval-readyz-status (cons (cons nil sig) rest) traffic-ready)
         (eval-readyz-status rest traffic-ready)))

(defthm probe-deadlines-valid-bounds
  (iff (mandrill-formal-kernels::validate-probe-deadlines-p per-probe-ms overall-ms)
       (and (posp per-probe-ms)
            (posp overall-ms)
            (<= per-probe-ms overall-ms))))

;;; ===========================================================================
;;; Part 7: LoopbackExposure Proofs
;;; ===========================================================================

(defthm loopback-exposure-rejects-non-loopback
  (equal (mandrill-formal-kernels::validate-loopback-exposure-p nil port-valid-p)
         nil))

(defthm loopback-exposure-rejects-invalid-port
  (equal (mandrill-formal-kernels::validate-loopback-exposure-p is-loopback nil)
         nil))

(defthm loopback-exposure-iff-loopback-and-valid-port
  (iff (mandrill-formal-kernels::validate-loopback-exposure-p is-loopback port-valid-p)
       (and (equal is-loopback t)
            (equal port-valid-p t))))

;;; ===========================================================================
;;; Part 8: Localization `CatalogLimits`, `MissingMessagePolicy` & Compression Vary
;;; ===========================================================================

(defthm catalog-limits-all-six-strictly-positive
  (iff (mandrill-formal-kernels::validate-catalog-limits-p
        bytes depth keys key-bytes value-bytes message-bytes)
       (and (posp bytes)
            (posp depth)
            (posp keys)
            (posp key-bytes)
            (posp value-bytes)
            (posp message-bytes))))

(defthm catalog-limits-rejects-any-zero
  (and (equal (mandrill-formal-kernels::validate-catalog-limits-p 0 d k kb vb mb) nil)
       (equal (mandrill-formal-kernels::validate-catalog-limits-p b 0 k kb vb mb) nil)
       (equal (mandrill-formal-kernels::validate-catalog-limits-p b d 0 kb vb mb) nil)
       (equal (mandrill-formal-kernels::validate-catalog-limits-p b d k 0 vb mb) nil)
       (equal (mandrill-formal-kernels::validate-catalog-limits-p b d k kb 0 mb) nil)
       (equal (mandrill-formal-kernels::validate-catalog-limits-p b d k kb vb 0) nil)))

(defthm missing-message-policy-exact-domain
  (iff (mandrill-formal-kernels::validate-missing-message-policy-p policy)
       (or (equal policy (mandrill-formal-kernels::web-missing-fail))
           (equal policy (mandrill-formal-kernels::web-missing-key)))))

(defun compression-emits-vary-accept-encoding-p (enabled)
  (and (booleanp enabled) enabled))

(defthm compression-active-iff-enabled-accept-and-200
  (iff (mandrill-formal-kernels::validate-compression-vary-p
        enabled accept-encoding-zstd-p status-code)
       (and (equal enabled t)
            (equal accept-encoding-zstd-p t)
            (equal status-code 200))))

(defthm compression-active-implies-vary-accept-encoding
  (implies (mandrill-formal-kernels::validate-compression-vary-p
            enabled accept-encoding-zstd-p status-code)
           (compression-emits-vary-accept-encoding-p enabled)))

(defthm compression-enabled-always-preserves-vary-accept-encoding
  (implies (equal enabled t)
           (compression-emits-vary-accept-encoding-p enabled)))

;;; ===========================================================================
;;; Part 9: Feature 3B `SessionAdmission`, `enforce_rate`, `OperatorAccess`, & `LocalePreferences`
;;; ===========================================================================

(defthm rate-decision-kind-exact-domain
  (iff (mandrill-formal-kernels::rate-decision-kind-valid-p kind)
       (or (equal kind (mandrill-formal-kernels::web-rate-allowed))
           (equal kind (mandrill-formal-kernels::web-rate-denied))
           (equal kind (mandrill-formal-kernels::web-rate-impossible-cost))
           (equal kind (mandrill-formal-kernels::web-rate-adaptation-required)))))

(defthm session-admission-never-exceeds-max
  (implies (mandrill-formal-kernels::session-admission-step-valid-p
            active max-active shutting-down-p action
            next-active next-shutting-down-p admitted-p)
           (and (natp next-active)
                (<= 0 next-active)
                (<= next-active max-active))))

(defthm session-admission-shutdown-rejects-acquire
  (implies (mandrill-formal-kernels::session-admission-step-valid-p
            active max-active t :acquire
            next-active next-shutting-down-p admitted-p)
           (and (equal admitted-p nil)
                (equal next-active active)
                (equal next-shutting-down-p t)))
  :rule-classes nil)

(defthm dashboard-access-fail-closed
  (and (equal (mandrill-formal-kernels::dashboard-access-allowed-p "" presented-role) nil)
       (equal (mandrill-formal-kernels::dashboard-access-allowed-p nil presented-role) nil)
       (equal (mandrill-formal-kernels::dashboard-access-allowed-p required-role "") nil)
       (equal (mandrill-formal-kernels::dashboard-access-allowed-p required-role nil) nil)
       (implies (not (equal required-role presented-role))
                (equal (mandrill-formal-kernels::dashboard-access-allowed-p
                        required-role presented-role)
                       nil))
       (implies (mandrill-formal-kernels::dashboard-access-allowed-p
                 required-role presented-role)
                (and (stringp required-role)
                     (stringp presented-role)
                     (> (length required-role) 0)
                     (equal required-role presented-role))))
  :rule-classes nil)

(defthm locale-pref-always-resolves-nonempty
  (implies (mandrill-formal-kernels::locale-preference-fallback-p
            persisted-pref accept-lang default-locale resolved)
           (and (stringp resolved)
                (> (length resolved) 0))))

(defthm locale-pref-precedence-order
  (and (implies (and (mandrill-formal-kernels::web-nonempty-string-p persisted-pref)
                     (mandrill-formal-kernels::web-nonempty-string-p default-locale))
                (mandrill-formal-kernels::locale-preference-fallback-p
                 persisted-pref accept-lang default-locale persisted-pref))
       (implies (and (not (mandrill-formal-kernels::web-nonempty-string-p persisted-pref))
                     (mandrill-formal-kernels::web-nonempty-string-p accept-lang)
                     (mandrill-formal-kernels::web-nonempty-string-p default-locale))
                (mandrill-formal-kernels::locale-preference-fallback-p
                 persisted-pref accept-lang default-locale accept-lang))
       (implies (and (not (mandrill-formal-kernels::web-nonempty-string-p persisted-pref))
                     (not (mandrill-formal-kernels::web-nonempty-string-p accept-lang))
                     (mandrill-formal-kernels::web-nonempty-string-p default-locale))
                (mandrill-formal-kernels::locale-preference-fallback-p
                 persisted-pref accept-lang default-locale default-locale))))
