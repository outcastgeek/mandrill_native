;;;; cl/formal/kernels/web-policy-kernel.lisp
;;;;
;;;; Domain 19: Guard-verified pure ANSI-CL `effect_server_web` policy kernel —
;;;; feature flags, HSTS & trusted forwarding, CORS, MethodOverride, OutputCache,
;;;; Maintenance & Session Admission, Availability Probes, LoopbackExposure,
;;;; Localization CatalogLimits & MissingMessagePolicy, and Compression Vary.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `cl/formal/mandrill-formal-kernels.asd` with
;;;; ZERO ACL2 runtime packages loaded.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; ===========================================================================
;;; 1. Domain 19 Constants (1:1 with `crates/effect_server_web` & runtime)
;;; ===========================================================================

;;; Feature flags (bitmask)

(defun web-flag-csp-nonce ()
  "Feature flag bit for CSP nonce generation (`1 << 0`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun web-flag-hsts ()
  "Feature flag bit for Strict-Transport-Security (`1 << 1`)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun web-flag-compression ()
  "Feature flag bit for response compression (`1 << 2`)."
  (declare (xargs :guard t :verify-guards t))
  4)

(defun web-flag-cors ()
  "Feature flag bit for Cross-Origin Resource Sharing (`1 << 3`)."
  (declare (xargs :guard t :verify-guards t))
  8)

(defun web-flag-etag ()
  "Feature flag bit for automatic ETag generation/validation (`1 << 4`)."
  (declare (xargs :guard t :verify-guards t))
  16)

(defun web-flag-output-cache ()
  "Feature flag bit for bounded response output caching (`1 << 5`)."
  (declare (xargs :guard t :verify-guards t))
  32)

(defun web-flag-valid-mask ()
  "Bitmask of all valid `effect_server_web` feature flags (`63`)."
  (declare (xargs :guard t :verify-guards t))
  63)

;;; Maintenance modes

(defun web-maint-open ()
  "Maintenance mode tag for `MaintenanceMode::Open`."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun web-maint-read-only ()
  "Maintenance mode tag for `MaintenanceMode::ReadOnly`."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun web-maint-draining ()
  "Maintenance mode tag for `MaintenanceMode::Draining`."
  (declare (xargs :guard t :verify-guards t))
  2)

;;; Admission classes

(defun web-admit-read ()
  "Admission class tag for safe read requests."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun web-admit-mutation ()
  "Admission class tag for state-mutating requests."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun web-admit-new-session ()
  "Admission class tag for new-session creation requests."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun web-admit-operational ()
  "Admission class tag for operational/health/readiness/liveness requests."
  (declare (xargs :guard t :verify-guards t))
  3)

;;; Forwarded header family

(defun web-fwd-standard ()
  "Forwarded header family tag for RFC 7239 `Forwarded`."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun web-fwd-legacy ()
  "Forwarded header family tag for `X-Forwarded-*`."
  (declare (xargs :guard t :verify-guards t))
  1)

;;; Probe roles

(defun web-probe-health ()
  "Probe role tag for `/healthz`."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun web-probe-readiness ()
  "Probe role tag for `/readyz`."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun web-probe-liveness ()
  "Probe role tag for `/livez`."
  (declare (xargs :guard t :verify-guards t))
  2)

;;; Probe signal states

(defun web-signal-available ()
  "Probe signal tag for `ProbeSignal::Available`."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun web-signal-unavailable ()
  "Probe signal tag for `ProbeSignal::Unavailable`."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun web-signal-timed-out ()
  "Probe signal tag for `ProbeSignal::TimedOut`."
  (declare (xargs :guard t :verify-guards t))
  2)

;;; Localization missing message policies

(defun web-missing-fail ()
  "Missing message policy tag for `MissingMessagePolicy::Fail`."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun web-missing-key ()
  "Missing message policy tag for `MissingMessagePolicy::ReturnKey`."
  (declare (xargs :guard t :verify-guards t))
  1)

;;; Maintenance decision codes

(defun web-admit-allow ()
  "Maintenance decision tag: admit request."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun web-admit-reject-503 ()
  "Maintenance decision tag: reject with HTTP 503 + `Retry-After`."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun web-admit-reject-write-hold-503 ()
  "Maintenance decision tag: reject with HTTP 503 + `X-Write-Hold` + `Retry-After`."
  (declare (xargs :guard t :verify-guards t))
  2)

;;; ===========================================================================
;;; 2. Guard-Verified Validators & Decision Reducers
;;; ===========================================================================

(defun web-feature-flags-valid-p (flags)
  "Valid iff `flags` is a natural number within the valid bitmask `0..63`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp flags)
       (<= flags (web-flag-valid-mask))))

(defun validate-hsts-policy-p (max-age-secs include-subdomains preload)
  "Valid HSTS policy: positive `max-age-secs`, booleans, and `preload` implies `include-subdomains`."
  (declare (xargs :guard t :verify-guards t))
  (and (posp max-age-secs)
       (booleanp include-subdomains)
       (booleanp preload)
       (or (not preload) include-subdomains)))

(defun emit-hsts-header-p (hsts-enabled secure-transport)
  "Emit `Strict-Transport-Security` iff HSTS is enabled AND transport is verified secure."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp hsts-enabled)
       (booleanp secure-transport)
       hsts-enabled
       secure-transport))

(defun validate-cors-policy-p
    (wildcard-origin credentials methods-nonempty wildcard-method wildcard-header wildcard-expose max-age-secs)
  "Valid CORS policy: non-empty methods, natural `max-age-secs`, and never `credentials=t` with any wildcard."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp wildcard-origin)
       (booleanp credentials)
       (booleanp methods-nonempty)
       (booleanp wildcard-method)
       (booleanp wildcard-header)
       (booleanp wildcard-expose)
       (natp max-age-secs)
       methods-nonempty
       (not (and credentials
                 (or wildcard-origin
                     wildcard-method
                     wildcard-header
                     wildcard-expose)))))

(defun cors-emit-credentials-and-wildcard-p (wildcard-origin credentials)
  "True iff both wildcard origin and credentials would be emitted (always NIL for any valid CORS policy)."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp wildcard-origin)
       (booleanp credentials)
       wildcard-origin
       credentials))

(defun validate-trusted-forwarding-p (peer-count hops header-family)
  "Valid trusted forwarding config: positive `peer-count`, positive `hops`, and standard (0) or legacy (1) header family."
  (declare (xargs :guard t :verify-guards t))
  (and (posp peer-count)
       (posp hops)
       (or (eql header-family (web-fwd-standard))
           (eql header-family (web-fwd-legacy)))))

(defun resolve-forwarding-secure-p (peer-trusted-p hops-used max-hops proto-https-p)
  "Resolve whether forwarded transport is verified HTTPS; never trusts untrusted peers or exceeded hop budgets."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp peer-trusted-p)
       (booleanp proto-https-p)
       peer-trusted-p
       (posp max-hops)
       (natp hops-used)
       (<= hops-used max-hops)
       proto-https-p))

(defun validate-method-override-p
    (allowed-empty-p allows-safe-method-p field-empty-p form-bytes body-limit-bytes)
  "Valid MethodOverride policy: non-empty allowed set, no safe methods, non-empty field name, and `0 < form-bytes <= body-limit-bytes`."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp allowed-empty-p)
       (booleanp allows-safe-method-p)
       (booleanp field-empty-p)
       (not allowed-empty-p)
       (not allows-safe-method-p)
       (not field-empty-p)
       (posp form-bytes)
       (posp body-limit-bytes)
       (<= form-bytes body-limit-bytes)))

(defun validate-output-cache-policy-p
    (name-nonempty response-bytes key-bytes entries max-active retain-ms has-auth-vary has-cookie-vary has-dup-vary)
  "Valid `FiniteOutputPolicy`: non-empty name, positive bounds, `max-active <= entries`, and no Authorization/Cookie/duplicate vary headers."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp name-nonempty)
       (booleanp has-auth-vary)
       (booleanp has-cookie-vary)
       (booleanp has-dup-vary)
       name-nonempty
       (posp response-bytes)
       (posp key-bytes)
       (posp entries)
       (posp max-active)
       (posp retain-ms)
       (<= max-active entries)
       (not has-auth-vary)
       (not has-cookie-vary)
       (not has-dup-vary)))

(defun output-cache-eligible-p (enabled has-auth-header has-set-cookie status-code)
  "Response is cache-eligible iff output cache is enabled, unauthenticated, has no `Set-Cookie`, and status is HTTP 200."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp enabled)
       (booleanp has-auth-header)
       (booleanp has-set-cookie)
       enabled
       (not has-auth-header)
       (not has-set-cookie)
       (eql status-code 200)))

(defun output-cache-partition-match-p (entry-partition req-partition)
  "Exact partition equality check preventing cross-partition cache leakage."
  (declare (xargs :guard t :verify-guards t))
  (equal entry-partition req-partition))

(defun validate-maintenance-config-p (mode retry-after-secs)
  "Valid maintenance config: mode in `{0, 1, 2}` and strictly positive `retry-after-secs`."
  (declare (xargs :guard t :verify-guards t))
  (and (or (eql mode (web-maint-open))
           (eql mode (web-maint-read-only))
           (eql mode (web-maint-draining)))
       (posp retry-after-secs)))

(defun maintenance-decision (mode admit-class)
  "Total fail-closed maintenance admission reducer over `(mode, admit-class)`."
  (declare (xargs :guard t :verify-guards t))
  (let ((valid-class
         (or (eql admit-class (web-admit-read))
             (eql admit-class (web-admit-mutation))
             (eql admit-class (web-admit-new-session))
             (eql admit-class (web-admit-operational)))))
    (cond
      ((not valid-class) (web-admit-reject-503))
      ((eql mode (web-maint-open)) (web-admit-allow))
      ((eql mode (web-maint-read-only))
       (if (or (eql admit-class (web-admit-read))
               (eql admit-class (web-admit-operational)))
           (web-admit-allow)
           (web-admit-reject-write-hold-503)))
      ((eql mode (web-maint-draining))
       (if (eql admit-class (web-admit-operational))
           (web-admit-allow)
           (web-admit-reject-503)))
      (t (web-admit-reject-503)))))

(defun validate-probe-deadlines-p (per-probe-ms overall-ms)
  "Valid `ProbeDeadlines`: both positive and `per-probe-ms <= overall-ms`."
  (declare (xargs :guard t :verify-guards t))
  (and (posp per-probe-ms)
       (posp overall-ms)
       (<= per-probe-ms overall-ms)))

(defun aggregate-readiness-status (required-all-available traffic-ready)
  "Aggregate `/readyz` HTTP status: `200` iff all required probes are available and traffic is ready; else `503`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (booleanp required-all-available)
           (booleanp traffic-ready)
           required-all-available
           traffic-ready)
      200
      503))

(defun probe-signal-healthy-p (signal-state)
  "True iff `signal-state` is `ProbeSignal::Available` (0)."
  (declare (xargs :guard t :verify-guards t))
  (eql signal-state (web-signal-available)))

(defun validate-loopback-exposure-p (is-loopback port-valid-p)
  "Valid `LoopbackExposure`: requires loopback bind address and valid port."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp is-loopback)
       (booleanp port-valid-p)
       is-loopback
       port-valid-p))

(defun validate-catalog-limits-p (bytes depth keys key-bytes value-bytes message-bytes)
  "Valid `CatalogLimits`: all 6 resource bounds strictly positive."
  (declare (xargs :guard t :verify-guards t))
  (and (posp bytes)
       (posp depth)
       (posp keys)
       (posp key-bytes)
       (posp value-bytes)
       (posp message-bytes)))

(defun validate-missing-message-policy-p (policy)
  "Valid `MissingMessagePolicy`: `0` (Fail) or `1` (ReturnKey)."
  (declare (xargs :guard t :verify-guards t))
  (or (eql policy (web-missing-fail))
      (eql policy (web-missing-key))))

(defun validate-compression-vary-p (enabled accept-encoding-zstd-p status-code)
  "Compress response body iff compression is enabled, client accepts encoding, and status is HTTP 200."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp enabled)
       (booleanp accept-encoding-zstd-p)
       enabled
       accept-encoding-zstd-p
       (eql status-code 200)))
