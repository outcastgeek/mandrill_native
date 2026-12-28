;;;; cl/effect_server_web/subsystems.lisp
;;;;
;;;; Phase R12 / Domain 19 `crates/effect_server_web` subsystems:
;;;; - Partition-isolated `OutputCache` & `DependentReadThrough`
;;;; - `Maintenance` mode & `AdmissionClass` fail-closed gate
;;;; - `Availability` probes (`/healthz`, `/readyz`, `/livez`)
;;;; - OS `DiagnosticsSnapshot`
;;;; - Labeled Prometheus counters/gauges/histograms & loopback exporter host
;;;; - Certified Domain 19 ACL2 kernel predicate re-exports (`mandrill-formal-kernels`)

(in-package #:effect-server-web)

;; Certified Domain 19 Kernel Helpers (Pure ANSI-CL, Zero ACL2 Runtime) --------

(cl:defun %vary-headers-analysis (raw)
  "Analyze comma-separated vary-headers string for Authorization, Cookie, and duplicates."
  (cl:let ((toks (%split-csv-tokens raw))
           (seen cl:nil)
           (has-auth cl:nil)
           (has-cookie cl:nil)
           (has-dup cl:nil))
    (cl:dolist (tok toks)
      (cl:let ((low (cl:string-downcase tok)))
        (cl:when (cl:string= low "authorization") (cl:setf has-auth cl:t))
        (cl:when (cl:string= low "cookie") (cl:setf has-cookie cl:t))
        (cl:if (cl:member low seen :test #'cl:string=)
               (cl:setf has-dup cl:t)
               (cl:push low seen))))
    (cl:values has-auth has-cookie has-dup)))

(cl:defun %loopback-bind-addr-analysis (addr)
  "Return `(values is-loopback-p port-valid-p)` for HOST:PORT / [IPV6]:PORT."
  (cl:when (cl:not (cl:stringp addr))
    (cl:return-from %loopback-bind-addr-analysis (cl:values cl:nil cl:nil)))
  (cl:let ((trimmed (cl:string-trim '(#\Space #\Tab #\Return #\Newline) addr)))
    (cl:when (cl:zerop (cl:length trimmed))
      (cl:return-from %loopback-bind-addr-analysis (cl:values cl:nil cl:nil)))
    (cl:multiple-value-bind (host port-str)
        (cl:if (cl:char= (cl:char trimmed 0) #\[)
               (cl:let ((close-idx (cl:position #\] trimmed)))
                 (cl:if (cl:and close-idx
                                (cl:< (cl:1+ close-idx) (cl:length trimmed))
                                (cl:char= (cl:char trimmed (cl:1+ close-idx)) #\:))
                        (cl:values (cl:subseq trimmed 1 close-idx)
                                   (cl:subseq trimmed (cl:+ close-idx 2)))
                        (cl:values "" "")))
               (cl:let ((colon-idx (cl:position #\: trimmed :from-end cl:t)))
                 (cl:if (cl:and colon-idx (cl:not (cl:position #\: trimmed :end colon-idx)))
                        (cl:values (cl:subseq trimmed 0 colon-idx)
                                   (cl:subseq trimmed (cl:1+ colon-idx)))
                        (cl:values "" ""))))
      (cl:let* ((low-host (cl:string-downcase host))
                (is-loop (cl:or (cl:string= low-host "127.0.0.1")
                                (cl:string= low-host "::1")
                                (cl:string= low-host "localhost")))
                (port (cl:and (cl:plusp (cl:length port-str))
                              (cl:every #'cl:digit-char-p port-str)
                              (cl:parse-integer port-str)))
                (port-ok (cl:and (cl:integerp port) (cl:>= port 0) (cl:<= port 65535))))
        (cl:values is-loop port-ok)))))

(coalton-toplevel

  ;; Certified Domain 19 ACL2 predicate re-exports -----------------------------

  (declare emit-hsts-header? (Boolean * Boolean -> Boolean))
  (define (emit-hsts-header? hsts-enabled? secure-transport?)
    "True iff `Strict-Transport-Security` should be emitted (ACL2 `emit-hsts-header-p`)."
    (lisp (-> Boolean) (hsts-enabled? secure-transport?)
      (fk:emit-hsts-header-p hsts-enabled? secure-transport?)))

  (declare cors-emit-credentials-and-wildcard? (Boolean * Boolean -> Boolean))
  (define (cors-emit-credentials-and-wildcard? wildcard-origin? credentials?)
    "True iff both wildcard origin and credentials would be emitted (ACL2 `cors-emit-credentials-and-wildcard-p`)."
    (lisp (-> Boolean) (wildcard-origin? credentials?)
      (fk:cors-emit-credentials-and-wildcard-p wildcard-origin? credentials?)))

  (declare resolve-forwarding-secure? (Boolean * U32 * U32 * Boolean -> Boolean))
  (define (resolve-forwarding-secure? peer-trusted? hops-used max-hops proto-https?)
    "True iff forwarded transport is verified HTTPS within hop limit (ACL2 `resolve-forwarding-secure-p`)."
    (lisp (-> Boolean) (peer-trusted? hops-used max-hops proto-https?)
      (fk:resolve-forwarding-secure-p peer-trusted? hops-used max-hops proto-https?)))

  (declare output-cache-eligible? (Boolean * Boolean * Boolean * U16 -> Boolean))
  (define (output-cache-eligible? enabled? has-auth? has-set-cookie? status-code)
    "True iff response is eligible for output caching (ACL2 `output-cache-eligible-p`)."
    (lisp (-> Boolean) (enabled? has-auth? has-set-cookie? status-code)
      (fk:output-cache-eligible-p enabled? has-auth? has-set-cookie? status-code)))

  (declare output-cache-partition-match? (String * String -> Boolean))
  (define (output-cache-partition-match? entry-partition req-partition)
    "Exact partition equality preventing cross-partition cache leakage (ACL2 `output-cache-partition-match-p`)."
    (lisp (-> Boolean) (entry-partition req-partition)
      (fk:output-cache-partition-match-p entry-partition req-partition)))

  (declare compression-vary-eligible? (Boolean * Boolean * U16 -> Boolean))
  (define (compression-vary-eligible? enabled? accept-encoding-zstd? status-code)
    "True iff response should be compressed with `Vary: Accept-Encoding` (ACL2 `validate-compression-vary-p`)."
    (lisp (-> Boolean) (enabled? accept-encoding-zstd? status-code)
      (fk:validate-compression-vary-p enabled? accept-encoding-zstd? status-code))))

;; 1. Partition-Isolated `OutputCache` & `DependentReadThrough` ----------------

(eff:def-record OutputCacheConfig (:prefix output-cache-config :builder output-cache-config)
  (:name             :string)
  (:vary-headers     :string :default "")
  (:response-bytes   :u64)
  (:key-bytes        :u64)
  (:entries          :u32)
  (:maximum-active   :u32)
  (:retain-ms        :u64)
  (:vary-query       :bool   :default coalton:False)
  (:max-dependencies :u32    :default 0))

(eff:def-record OutputCacheStats (:prefix output-cache-stats :eq cl:t)
  (:hits          :u64)
  (:misses        :u64)
  (:bypasses      :u64)
  (:invalidations :u64)
  (:entries       :u64)
  (:generation    :u64))

(coalton-toplevel

  (declare validate-output-cache-config (OutputCacheConfig -> (Result WebError OutputCacheConfig)))
  (define (validate-output-cache-config cfg)
    "Validate `OutputCacheConfig` against certified ACL2 Domain 19 `validate-output-cache-policy-p`."
    (let ((nm     (.name cfg))
          (vh     (.vary-headers cfg))
          (rbytes (.response-bytes cfg))
          (kbytes (.key-bytes cfg))
          (ents   (.entries cfg))
          (mact   (.maximum-active cfg))
          (retms  (.retain-ms cfg)))
      (let ((ok? (lisp (-> Boolean) (nm vh rbytes kbytes ents mact retms)
                   (cl:multiple-value-bind (has-auth has-cookie has-dup)
                       (%vary-headers-analysis vh)
                     (fk:validate-output-cache-policy-p
                      (cl:plusp (cl:length (cl:string-trim '(#\Space #\Tab #\Return #\Newline) nm)))
                      rbytes kbytes ents mact retms
                      has-auth has-cookie has-dup)))))
        (if ok?
            (Ok cfg)
            (Err (WebInvalidConfig "web-output-cache-configure: invalid output cache policy (non-empty name, positive bounds, max_active <= entries, no Authorization/Cookie/duplicate vary)"))))))

  (declare web-output-cache-configure ((eff:HasWeb :r) => OutputCacheConfig -> (eff:Effect :r WebError Unit)))
  (define (web-output-cache-configure cfg)
    "Validate and configure partition-isolated regional `OutputCache` in `REGION_WEB`."
    (do
      (valid <- (eff:eff-from-result (validate-output-cache-config cfg)))
      (let ((nm     (.name valid))
            (vh     (.vary-headers valid))
            (rbytes (.response-bytes valid))
            (kbytes (.key-bytes valid))
            (ents   (.entries valid))
            (mact   (.maximum-active valid))
            (retms  (.retain-ms valid))
            (vq     (.vary-query valid))
            (mdeps  (.max-dependencies valid)))
        (%web-ffi "web-output-cache-configure"
          (fn (rt-raw)
            (lisp (-> (Result I32 Unit))
                  (rt-raw nm vh rbytes kbytes ents mact retms vq mdeps)
              (rt:ffi-status
               (ffi:web-output-cache-configure
                rt-raw
                (ffi:make-output-cache-config
                 :name nm :vary-headers vh :response-bytes rbytes :key-bytes kbytes
                 :entries ents :maximum-active mact :retain-ms retms
                 :vary-query vq :max-dependencies mdeps)))))))))

  (declare web-output-cache-stats ((eff:HasWeb :r) => Void -> (eff:Effect :r WebError OutputCacheStats)))
  (define (web-output-cache-stats)
    "Snapshot regional `OutputCache` stats."
    (%web-ffi "web-output-cache-stats"
      (fn (rt-raw)
        (let ((mk OutputCacheStats))
          (lisp (-> (Result I32 OutputCacheStats)) (rt-raw mk)
            (cl:multiple-value-bind (st stats)
                (ffi:web-output-cache-stats rt-raw)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (coalton:call-coalton-function
                       mk
                       (ffi:output-cache-stats-hits stats)
                       (ffi:output-cache-stats-misses stats)
                       (ffi:output-cache-stats-bypasses stats)
                       (ffi:output-cache-stats-invalidations stats)
                       (ffi:output-cache-stats-entries stats)
                       (ffi:output-cache-stats-generation stats)))
                     (rt:make-result-err st))))))))

  (declare web-cache-invalidate-dependency ((eff:HasWeb :r) => String -> (eff:Effect :r WebError Unit)))
  (define (web-cache-invalidate-dependency dep)
    "Monotonically invalidate a dependency tag via `DependentReadThrough::invalidate_dependency`."
    (do
      (eff:require-non-empty dep (WebInvalidArg "web-cache-invalidate-dependency: dependency key must not be empty"))
      (%web-ffi "web-cache-invalidate-dependency"
        (fn (rt-raw)
          (lisp (-> (Result I32 Unit)) (rt-raw dep)
            (rt:ffi-status (ffi:web-cache-invalidate-dependency rt-raw dep))))))))

;; 2. `Maintenance` Mode & `AdmissionClass` Gate -------------------------------

(eff:def-enum MaintenanceMode (:prefix maintenance-mode
                               :code-type :u32
                               :code-fn maintenance-mode-code
                               :from-code maintenance-mode-from-code
                               :json cl:nil :sql cl:nil :html cl:nil)
  (MaintenanceOpen     :open      :code ffi:+mandrill-maintenance-open+)
  (MaintenanceReadOnly :read-only :code ffi:+mandrill-maintenance-read-only+)
  (MaintenanceDraining :draining  :code ffi:+mandrill-maintenance-draining+))

(eff:def-enum AdmissionClass (:prefix admission-class
                              :code-type :u32
                              :code-fn admission-class-code
                              :from-code admission-class-from-code
                              :json cl:nil :sql cl:nil :html cl:nil)
  (AdmissionRead        :read        :code ffi:+mandrill-admission-read+)
  (AdmissionMutation    :mutation    :code ffi:+mandrill-admission-mutation+)
  (AdmissionNewSession  :new-session :code ffi:+mandrill-admission-new-session+)
  (AdmissionOperational :operational :code ffi:+mandrill-admission-operational+))

(eff:def-record MaintenanceDecision (:prefix maintenance-decision)
  (:admitted :bool)
  (:headers  (:list srv:HeaderPair)))

(coalton-toplevel

  (declare maintenance-decision-code (MaintenanceMode * AdmissionClass -> U32))
  (define (maintenance-decision-code mode admit-class)
    "Compute certified ACL2 Domain 19 maintenance decision code (`0=allow`, `1=503`, `2=503+X-Write-Hold`)."
    (let ((m (maintenance-mode-code mode))
          (c (admission-class-code admit-class)))
      (lisp (-> U32) (m c) (fk:maintenance-decision m c))))

  (declare web-maintenance-init ((eff:HasWeb :r) => MaintenanceMode * U64 -> (eff:Effect :r WebError Unit)))
  (define (web-maintenance-init initial-mode retry-after-secs)
    "Validate via ACL2 `validate-maintenance-config-p` and initialize `Maintenance` in `REGION_WEB`."
    (let ((m (maintenance-mode-code initial-mode)))
      (let ((ok? (lisp (-> Boolean) (m retry-after-secs)
                   (fk:validate-maintenance-config-p m retry-after-secs))))
        (do
          (eff:require ok? (WebInvalidConfig "web-maintenance-init: invalid mode or retry-after-secs == 0"))
          (%web-ffi "web-maintenance-init"
            (fn (rt-raw)
              (lisp (-> (Result I32 Unit)) (rt-raw m retry-after-secs)
                (rt:ffi-status (ffi:web-maintenance-init rt-raw m retry-after-secs)))))))))

  (declare web-maintenance-set-mode ((eff:HasWeb :r) => MaintenanceMode -> (eff:Effect :r WebError Unit)))
  (define (web-maintenance-set-mode mode)
    "Atomically publish a new `MaintenanceMode`."
    (let ((m (maintenance-mode-code mode)))
      (%web-ffi "web-maintenance-set-mode"
        (fn (rt-raw)
          (lisp (-> (Result I32 Unit)) (rt-raw m)
            (rt:ffi-status (ffi:web-maintenance-set-mode rt-raw m)))))))

  (declare web-maintenance-get-mode ((eff:HasWeb :r) => Void -> (eff:Effect :r WebError MaintenanceMode)))
  (define (web-maintenance-get-mode)
    "Read the active `MaintenanceMode`."
    (%web-ffi "web-maintenance-get-mode"
      (fn (rt-raw)
        (let ((decode (fn (code) (eff:opt-or MaintenanceOpen (maintenance-mode-from-code code)))))
          (lisp (-> (Result I32 MaintenanceMode)) (rt-raw decode)
            (cl:multiple-value-bind (st code)
                (ffi:web-maintenance-get-mode rt-raw)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok (coalton:call-coalton-function decode code))
                     (rt:make-result-err st))))))))

  (declare web-maintenance-check ((eff:HasWeb :r) => AdmissionClass -> (eff:Effect :r WebError MaintenanceDecision)))
  (define (web-maintenance-check admit-class)
    "Evaluate `Maintenance::decision(admission_class)` and return admission + rejection headers."
    (let ((c (admission-class-code admit-class)))
      (%web-ffi "web-maintenance-check"
        (fn (rt-raw)
          (let ((mk MaintenanceDecision)
                (mk-hdr srv:make-header-pair))
            (lisp (-> (Result I32 MaintenanceDecision)) (rt-raw c mk mk-hdr)
              (cl:multiple-value-bind (st admitted-p hdr-alist)
                  (ffi:web-maintenance-check rt-raw c)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function
                         mk
                         (cl:not (cl:null admitted-p))
                         (cl:mapcar (cl:lambda (p)
                                      (coalton:call-coalton-function mk-hdr (cl:car p) (cl:cdr p)))
                                    hdr-alist)))
                       (rt:make-result-err st))))))))))

;; 3. `Availability` Probes (`/healthz`, `/readyz`, `/livez`) ------------------

(eff:def-enum ProbeRole (:prefix probe-role
                         :code-type :u32
                         :code-fn probe-role-code
                         :from-code probe-role-from-code
                         :json cl:nil :sql cl:nil :html cl:nil)
  (ProbeHealth    :health    :code ffi:+mandrill-probe-health+)
  (ProbeReadiness :readiness :code ffi:+mandrill-probe-readiness+)
  (ProbeLiveness  :liveness  :code ffi:+mandrill-probe-liveness+))

(eff:def-enum SignalState (:prefix signal-state
                           :code-type :u32
                           :code-fn signal-state-code
                           :from-code signal-state-from-code
                           :json cl:nil :sql cl:nil :html cl:nil)
  (SignalAvailable   :available   :code ffi:+mandrill-signal-available+)
  (SignalUnavailable :unavailable :code ffi:+mandrill-signal-unavailable+)
  (SignalTimedOut    :timed-out   :code ffi:+mandrill-signal-timed-out+))

(eff:def-record AvailabilityProbeSpec (:prefix availability-probe :builder availability-probe)
  (:name               :string)
  (:role               ProbeRole   :default effect-server-web:ProbeReadiness)
  (:required           :bool       :default coalton:True)
  (:initial-state      SignalState :default effect-server-web:SignalAvailable)
  (:simulated-delay-ms :u32        :default 0))

(eff:def-record AvailabilityConfig (:prefix availability-config :builder availability-config)
  (:service                       :string)
  (:probes                        (:list AvailabilityProbeSpec) :default coalton:Nil)
  (:per-probe-timeout-ms          :u64)
  (:overall-timeout-ms            :u64)
  (:parallelism                   :u32                          :default 1)
  (:use-maintenance-traffic-ready :bool                         :default coalton:False))

(eff:def-record AvailabilityReport (:prefix availability-report)
  (:http-status       :u16)
  (:accepting-traffic :bool)
  (:degraded          :bool)
  (:json              :string))

(coalton-toplevel

  (declare probe-signal-healthy? (SignalState -> Boolean))
  (define (probe-signal-healthy? state)
    "True iff `SignalState` is `SignalAvailable` (ACL2 `probe-signal-healthy-p`)."
    (let ((code (signal-state-code state)))
      (lisp (-> Boolean) (code) (fk:probe-signal-healthy-p code))))

  (declare aggregate-readiness-status (Boolean * Boolean -> U16))
  (define (aggregate-readiness-status required-all-available? traffic-ready?)
    "Compute aggregate `/readyz` HTTP status (`200` or `503`) via ACL2 `aggregate-readiness-status`."
    (lisp (-> U16) (required-all-available? traffic-ready?)
      (fk:aggregate-readiness-status required-all-available? traffic-ready?)))

  (declare validate-availability-config (AvailabilityConfig -> (Result WebError AvailabilityConfig)))
  (define (validate-availability-config cfg)
    "Validate `AvailabilityConfig` deadlines via certified ACL2 Domain 19 `validate-probe-deadlines-p`."
    (let ((per-ms (.per-probe-timeout-ms cfg))
          (all-ms (.overall-timeout-ms cfg))
          (par    (.parallelism cfg)))
      (let ((ok? (lisp (-> Boolean) (per-ms all-ms)
                   (fk:validate-probe-deadlines-p per-ms all-ms))))
        (cond
          ((eff:str-blank? (.service cfg))
           (Err (WebInvalidConfig "web-availability-configure: service name must not be empty")))
          ((not ok?)
           (Err (WebInvalidConfig "web-availability-configure: deadlines must be > 0 and per_probe <= overall")))
          ((== par 0)
           (Err (WebInvalidConfig "web-availability-configure: parallelism must be >= 1")))
          (True
           (Ok cfg))))))

  (declare web-availability-configure ((eff:HasWeb :r) => AvailabilityConfig -> (eff:Effect :r WebError Unit)))
  (define (web-availability-configure cfg)
    "Validate and configure `Availability` probes in `REGION_WEB`."
    (do
      (valid <- (eff:eff-from-result (validate-availability-config cfg)))
      (let ((svc    (.service valid))
            (probes (.probes valid))
            (per-ms (.per-probe-timeout-ms valid))
            (all-ms (.overall-timeout-ms valid))
            (par    (.parallelism valid))
            (use-m  (.use-maintenance-traffic-ready valid)))
        (%web-ffi "web-availability-configure"
          (fn (rt-raw)
            (lisp (-> (Result I32 Unit)) (rt-raw svc probes per-ms all-ms par use-m)
              (cl:let ((ffi-probes
                         (cl:mapcar (cl:lambda (p)
                                      (ffi:make-availability-probe-spec
                                       :name (availability-probe-name p)
                                       :role (probe-role-code (availability-probe-role p))
                                       :required (availability-probe-required p)
                                       :initial-state (signal-state-code (availability-probe-initial-state p))
                                       :simulated-delay-ms (availability-probe-simulated-delay-ms p)))
                                    probes)))
                (rt:ffi-status
                 (ffi:web-availability-configure
                  rt-raw
                  (ffi:make-availability-config
                   :service svc :probes ffi-probes
                   :per-probe-timeout-ms per-ms :overall-timeout-ms all-ms
                   :parallelism par :use-maintenance-traffic-ready use-m))))))))))

  (declare web-availability-report ((eff:HasWeb :r) => ProbeRole -> (eff:Effect :r WebError AvailabilityReport)))
  (define (web-availability-report role)
    "Execute probes for `role` and return official HTTP status, traffic readiness, degraded flag, and JSON."
    (let ((r (probe-role-code role)))
      (%web-ffi "web-availability-report"
        (fn (rt-raw)
          (let ((mk AvailabilityReport))
            (lisp (-> (Result I32 AvailabilityReport)) (rt-raw r mk)
              (cl:multiple-value-bind (st http-st accepting degraded json)
                  (ffi:web-availability-report rt-raw r)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function
                         mk http-st
                         (cl:not (cl:null accepting))
                         (cl:not (cl:null degraded))
                         (cl:or json "")))
                       (rt:make-result-err st))))))))))

;; 4. OS Process `DiagnosticsSnapshot` -----------------------------------------

(eff:def-record DiagnosticsSnapshot (:prefix diagnostics-snapshot)
  (:timestamp-unix-ms             :u64)
  (:process-id                    :u32)
  (:cpu-available                 :bool)
  (:cpu-us                        :u64)
  (:peak-rss-available            :bool)
  (:working-set-available         :bool)
  (:peak-rss-bytes                :u64)
  (:working-set-bytes             :u64)
  (:active-operations             :u64)
  (:gc-collections-available      :bool)
  (:managed-thread-pool-available :bool))

(coalton-toplevel

  (declare web-diagnostics-snapshot ((eff:HasWeb :r) => Void -> (eff:Effect :r WebError DiagnosticsSnapshot)))
  (define (web-diagnostics-snapshot)
    "Capture a real OS process telemetry snapshot via `effect_server_web::diagnostics::snapshot_process`."
    (%web-ffi "web-diagnostics-snapshot"
      (fn (rt-raw)
        (let ((mk DiagnosticsSnapshot))
          (lisp (-> (Result I32 DiagnosticsSnapshot)) (rt-raw mk)
            (cl:multiple-value-bind (st snap)
                (ffi:web-diagnostics-snapshot rt-raw)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (coalton:call-coalton-function
                       mk
                       (ffi:diagnostics-snapshot-timestamp-unix-ms snap)
                       (ffi:diagnostics-snapshot-process-id snap)
                       (cl:not (cl:null (ffi:diagnostics-snapshot-cpu-available snap)))
                       (ffi:diagnostics-snapshot-cpu-us snap)
                       (cl:not (cl:null (ffi:diagnostics-snapshot-peak-rss-available snap)))
                       (cl:not (cl:null (ffi:diagnostics-snapshot-working-set-available snap)))
                       (ffi:diagnostics-snapshot-peak-rss-bytes snap)
                       (ffi:diagnostics-snapshot-working-set-bytes snap)
                       (ffi:diagnostics-snapshot-active-operations snap)
                       (cl:not (cl:null (ffi:diagnostics-snapshot-gc-collections-available snap)))
                       (cl:not (cl:null (ffi:diagnostics-snapshot-managed-thread-pool-available snap)))))
                     (rt:make-result-err st)))))))))

;; 5. Labeled Prometheus Metrics & Loopback Exporter Host ----------------------

(eff:def-record PrometheusHostConfig (:prefix prometheus-host :builder prometheus-host-config)
  (:bind-addr          :string)
  (:scrape-path        :string :default "/metrics")
  (:max-output-bytes   :u64    :default (effect:bytes 1 mb))
  (:concurrent-scrapes :u32    :default 4)
  (:protocols          :u32    :default (coalton:lisp (coalton:-> coalton:U32) () mandrill-ffi:+mandrill-http-proto-http1+)))

(coalton-toplevel

  (declare validate-prometheus-host-config (PrometheusHostConfig -> (Result WebError PrometheusHostConfig)))
  (define (validate-prometheus-host-config cfg)
    "Validate `PrometheusHostConfig` bind address via certified ACL2 Domain 19 `validate-loopback-exposure-p`."
    (let ((addr (.bind-addr cfg))
          (path (.scrape-path cfg))
          (maxb (.max-output-bytes cfg))
          (conc (.concurrent-scrapes cfg)))
      (let ((loop-ok (lisp (-> Boolean) (addr)
                       (cl:multiple-value-bind (is-loop port-ok)
                           (%loopback-bind-addr-analysis addr)
                         (fk:validate-loopback-exposure-p is-loop port-ok)))))
        (cond
          ((not loop-ok)
           (Err (WebInvalidConfig "web-prometheus-start-loopback: bind-addr must be loopback with valid port")))
          ((eff:str-blank? path)
           (Err (WebInvalidConfig "web-prometheus-start-loopback: scrape-path must not be empty")))
          ((or (== maxb 0) (== conc 0))
           (Err (WebInvalidConfig "web-prometheus-start-loopback: max-output-bytes and concurrent-scrapes must be >= 1")))
          (True
           (Ok cfg))))))

  (declare web-prometheus-inc-counter-labeled
           ((eff:HasWeb :r) => String * String * (List (Tuple String String)) * U64
            -> (eff:Effect :r WebError Unit)))
  (define (web-prometheus-inc-counter-labeled name help labels delta)
    "Increment a labeled Prometheus `IntCounterVec` (or unlabeled `IntCounter` when `labels` is `Nil`)."
    (let ((lbl-alist (eff:pairs->cl-alist labels)))
      (do
        (eff:require (not (eff:str-blank? name)) (WebInvalidArg "web-prometheus-inc-counter-labeled: name must not be empty"))
        (eff:require (not (eff:str-blank? help)) (WebInvalidArg "web-prometheus-inc-counter-labeled: help must not be empty"))
        (%web-ffi "web-prometheus-inc-counter-labeled"
          (fn (rt-raw)
            (lisp (-> (Result I32 Unit)) (rt-raw name help lbl-alist delta)
              (rt:ffi-status (ffi:web-prometheus-inc-counter-labeled rt-raw name help lbl-alist delta))))))))

  (declare web-prometheus-set-gauge
           ((eff:HasWeb :r) => String * String * (List (Tuple String String)) * F64
            -> (eff:Effect :r WebError Unit)))
  (define (web-prometheus-set-gauge name help labels value)
    "Set a Prometheus `Gauge` or labeled `GaugeVec` value."
    (let ((lbl-alist (eff:pairs->cl-alist labels)))
      (do
        (eff:require (not (eff:str-blank? name)) (WebInvalidArg "web-prometheus-set-gauge: name must not be empty"))
        (eff:require (not (eff:str-blank? help)) (WebInvalidArg "web-prometheus-set-gauge: help must not be empty"))
        (%web-ffi "web-prometheus-set-gauge"
          (fn (rt-raw)
            (lisp (-> (Result I32 Unit)) (rt-raw name help lbl-alist value)
              (rt:ffi-status (ffi:web-prometheus-set-gauge rt-raw name help lbl-alist value))))))))

  (declare web-prometheus-observe-histogram
           ((eff:HasWeb :r) => String * String * (List (Tuple String String)) * (List F64) * F64
            -> (eff:Effect :r WebError Unit)))
  (define (web-prometheus-observe-histogram name help labels buckets value)
    "Observe a sample on a Prometheus `Histogram` or labeled `HistogramVec`."
    (let ((lbl-alist (eff:pairs->cl-alist labels)))
      (do
        (eff:require (not (eff:str-blank? name)) (WebInvalidArg "web-prometheus-observe-histogram: name must not be empty"))
        (eff:require (not (eff:str-blank? help)) (WebInvalidArg "web-prometheus-observe-histogram: help must not be empty"))
        (%web-ffi "web-prometheus-observe-histogram"
          (fn (rt-raw)
            (lisp (-> (Result I32 Unit)) (rt-raw name help lbl-alist buckets value)
              (rt:ffi-status (ffi:web-prometheus-observe-histogram rt-raw name help lbl-alist buckets value))))))))

  (declare web-prometheus-start-loopback
           ((eff:HasWeb :r) => PrometheusHostConfig -> (eff:Effect :r WebError U16)))
  (define (web-prometheus-start-loopback cfg)
    "Validate loopback exposure and start isolated Prometheus exporter host, returning bound port."
    (do
      (valid <- (eff:eff-from-result (validate-prometheus-host-config cfg)))
      (let ((addr (.bind-addr valid))
            (path (.scrape-path valid))
            (maxb (.max-output-bytes valid))
            (conc (.concurrent-scrapes valid))
            (prot (.protocols valid)))
        (%web-ffi "web-prometheus-start-loopback"
          (fn (rt-raw)
            (lisp (-> (Result I32 U16)) (rt-raw addr path maxb conc prot)
              (cl:multiple-value-bind (st port)
                  (ffi:web-prometheus-start-loopback
                   rt-raw
                   (ffi:make-prometheus-host-config
                    :bind-addr addr :scrape-path path :max-output-bytes maxb
                    :concurrent-scrapes conc :protocols prot))
                (cl:if (cl:zerop st)
                       (rt:make-result-ok port)
                       (rt:make-result-err st)))))))))

  (declare web-prometheus-stop-loopback ((eff:HasWeb :r) => Void -> (eff:Effect :r WebError Unit)))
  (define (web-prometheus-stop-loopback)
    "Deterministically stop the isolated loopback Prometheus exporter host."
    (%web-ffi "web-prometheus-stop-loopback"
      (fn (rt-raw)
        (lisp (-> (Result I32 Unit)) (rt-raw)
          (rt:ffi-status (ffi:web-prometheus-stop-loopback rt-raw))))))

  (declare with-prometheus-loopback
           ((eff:HasWeb :r)
            => PrometheusHostConfig * (U16 -> (eff:Effect :r WebError :a))
            -> (eff:Effect :r WebError :a)))
  (define (with-prometheus-loopback cfg use-fn)
    "Bracket starting the isolated loopback Prometheus exporter host and stopping it uninterruptibly on every `Exit`."
    (eff:eff-bracket
     (web-prometheus-start-loopback cfg)
     (fn (_ _) (eff:eff-ignore (web-prometheus-stop-loopback)))
     use-fn)))

;; 6. `SessionAdmission` & `enforce_rate` (`effect_server_web::admission`) ----

(eff:def-enum WebRateDecisionKind (:prefix web-rate-decision-kind
                                   :code-type :u32
                                   :code-fn web-rate-decision-kind-code
                                   :from-code web-rate-decision-kind-from-code
                                   :json cl:nil :sql cl:nil :html cl:nil)
  (WebRateAllowed            :allowed             :code ffi:+mandrill-web-rate-allowed+)
  (WebRateDenied             :denied              :code ffi:+mandrill-web-rate-denied+)
  (WebRateImpossibleCost     :impossible-cost     :code ffi:+mandrill-web-rate-impossible-cost+)
  (WebRateAdaptationRequired :adaptation-required :code ffi:+mandrill-web-rate-adaptation-required+))

(eff:def-record WebRateDecision (:prefix web-rate-decision :eq cl:t)
  (:allowed        :bool)
  (:kind           WebRateDecisionKind)
  (:remaining      :u64)
  (:retry-after-ms :u64))

(coalton-toplevel

  (declare web-session-admission-init ((eff:HasWeb :r) => U32 -> (eff:Effect :r WebError Unit)))
  (define (web-session-admission-init maximum)
    "Initialize bounded `effect_server_web::admission::SessionAdmission` in `REGION_WEB`."
    (do
      (eff:require (> maximum 0)
                   (WebInvalidConfig "web-session-admission-init: maximum must be >= 1"))
      (%web-ffi "web-session-admission-init"
        (fn (rt-raw)
          (lisp (-> (Result I32 Unit)) (rt-raw maximum)
            (rt:ffi-status (ffi:web-session-admission-init rt-raw maximum)))))))

  (declare web-session-acquire ((eff:HasWeb :r) => Void -> (eff:Effect :r WebError U64)))
  (define (web-session-acquire)
    "Acquire one scoped `SessionAdmission` permit, returning its handle ID."
    (%web-ffi "web-session-acquire"
      (fn (rt-raw)
        (lisp (-> (Result I32 U64)) (rt-raw)
          (rt:ffi-result (ffi:web-session-acquire rt-raw))))))

  (declare web-session-release ((eff:HasWeb :r) => U64 -> (eff:Effect :r WebError Unit)))
  (define (web-session-release session-id)
    "Release a previously acquired `SessionAdmission` permit handle deterministically."
    (%web-ffi "web-session-release"
      (fn (rt-raw)
        (lisp (-> (Result I32 Unit)) (rt-raw session-id)
          (rt:ffi-status (ffi:web-session-release rt-raw session-id))))))

  (declare web-session-active ((eff:HasWeb :r) => Void -> (eff:Effect :r WebError UFix)))
  (define (web-session-active)
    "Read the active live session count from `SessionAdmission::active`."
    (%web-ffi "web-session-active"
      (fn (rt-raw)
        (lisp (-> (Result I32 UFix)) (rt-raw)
          (rt:ffi-result (ffi:web-session-active rt-raw))))))

  (declare web-session-admission-shutdown ((eff:HasWeb :r) => Void -> (eff:Effect :r WebError Unit)))
  (define (web-session-admission-shutdown)
    "Close new session admission and drain reservations via `SessionAdmission::shutdown`."
    (%web-ffi "web-session-admission-shutdown"
      (fn (rt-raw)
        (lisp (-> (Result I32 Unit)) (rt-raw)
          (rt:ffi-status (ffi:web-session-admission-shutdown rt-raw))))))

  (declare with-session-admission
           ((eff:HasWeb :r)
            => (U64 -> (eff:Effect :r WebError :a))
            -> (eff:Effect :r WebError :a)))
  (define (with-session-admission use-fn)
    "Bracket acquiring a `SessionAdmission` permit and releasing it uninterruptibly on every `Exit`."
    (eff:eff-bracket
     (web-session-acquire)
     (fn (sid _) (eff:eff-ignore (web-session-release sid)))
     use-fn))

  (declare web-rate-limit-init ((eff:HasWeb :r) => U64 * U64 * U32 -> (eff:Effect :r WebError Unit)))
  (define (web-rate-limit-init capacity period-ms max-partitions)
    "Initialize `effect_server_web::admission::enforce_rate` backing in `REGION_WEB`."
    (do
      (eff:require (> capacity 0)
                   (WebInvalidConfig "web-rate-limit-init: capacity must be >= 1"))
      (eff:require (> period-ms 0)
                   (WebInvalidConfig "web-rate-limit-init: period-ms must be >= 1"))
      (eff:require (> max-partitions 0)
                   (WebInvalidConfig "web-rate-limit-init: max-partitions must be >= 1"))
      (%web-ffi "web-rate-limit-init"
        (fn (rt-raw)
          (lisp (-> (Result I32 Unit)) (rt-raw capacity period-ms max-partitions)
            (rt:ffi-status (ffi:web-rate-limit-init rt-raw capacity period-ms max-partitions)))))))

  (declare web-rate-limit-enforce
           ((eff:HasWeb :r) => String * U64 * I64 -> (eff:Effect :r WebError WebRateDecision)))
  (define (web-rate-limit-enforce partition cost now-utc-ms)
    "Evaluate `effect_server_web::admission::enforce_rate` (`now-utc-ms = 0` uses runtime wall clock)."
    (do
      (eff:require-non-empty partition (WebInvalidArg "web-rate-limit-enforce: partition must not be empty"))
      (eff:require (> cost 0) (WebInvalidArg "web-rate-limit-enforce: cost must be >= 1"))
      (%web-ffi "web-rate-limit-enforce"
        (fn (rt-raw)
          (let ((mk WebRateDecision)
                (decode-kind (fn (code) (eff:opt-or WebRateDenied (web-rate-decision-kind-from-code code)))))
            (lisp (-> (Result I32 WebRateDecision)) (rt-raw partition cost now-utc-ms mk decode-kind)
              (cl:multiple-value-bind (st allowed-p code remaining retry-ms)
                  (ffi:web-rate-limit-enforce rt-raw partition cost :now-utc-ms now-utc-ms)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function
                         mk
                         (cl:not (cl:null allowed-p))
                         (coalton:call-coalton-function decode-kind code)
                         remaining
                         retry-ms))
                       (rt:make-result-err st))))))))))

;; 7. `application`, `observability`, `dashboard`, `database`, `identity`, `rendering`

(eff:def-record WebApplicationSummary (:prefix web-application-summary :eq cl:t)
  (:startup-frames     :ufix)
  (:per-request-frames :ufix)
  (:recipe-bytes       :ufix)
  (:work-bytes         :ufix)
  (:has-static-assets  :bool))

(eff:def-record WebObservabilityStatus (:prefix web-observability-status :eq cl:t)
  (:enabled              :bool)
  (:max-concurrent-spans :u32)
  (:span-name            :string))

(eff:def-record WebDashboardAccess (:prefix web-dashboard-access)
  (:allowed         :bool)
  (:fragment-target :string)
  (:snapshot        DiagnosticsSnapshot))

(eff:def-record WebDatabaseStatus (:prefix web-database-status :eq cl:t)
  (:ready                  :bool)
  (:sync-available         :bool)
  (:cdc-operations         :i64)
  (:main-wal-bytes         :u64)
  (:revert-wal-bytes       :u64)
  (:network-sent-bytes     :ufix)
  (:network-received-bytes :ufix))

(eff:def-enum WebIdentityStageKind (:prefix web-identity-stage-kind
                                    :code-type :u32
                                    :code-fn web-identity-stage-kind-code
                                    :from-code web-identity-stage-kind-from-code
                                    :json cl:nil :sql cl:nil :html cl:nil)
  (WebIdentityVerifiedBearer         :verified-bearer          :code ffi:+mandrill-web-identity-stage-verified-bearer+)
  (WebIdentityPreparedVerifiedBearer :prepared-verified-bearer :code ffi:+mandrill-web-identity-stage-prepared-verified-bearer+)
  (WebIdentityVerifiedCookie         :verified-cookie          :code ffi:+mandrill-web-identity-stage-verified-cookie+)
  (WebIdentityPreparedVerifiedCookie :prepared-verified-cookie :code ffi:+mandrill-web-identity-stage-prepared-verified-cookie+)
  (WebIdentityServerAntiforgery      :server-antiforgery       :code ffi:+mandrill-web-identity-stage-server-antiforgery+))

(coalton-toplevel

  (declare web-application-describe
           ((eff:HasWeb :r) => String * U32 -> (eff:Effect :r WebError WebApplicationSummary)))
  (define (web-application-describe listen-addr protocols)
    "Assemble an inert `PreparedWeb` descriptor via `web!` and report compiler-derived hook frame demands."
    (do
      (eff:require-non-empty listen-addr (WebInvalidArg "web-application-describe: listen-addr must not be empty"))
      (%web-ffi "web-application-describe"
        (fn (rt-raw)
          (let ((mk WebApplicationSummary))
            (lisp (-> (Result I32 WebApplicationSummary)) (rt-raw listen-addr protocols mk)
              (cl:multiple-value-bind (st sf prf rb wb has-static)
                  (ffi:web-application-describe rt-raw listen-addr protocols)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function
                         mk sf prf rb wb (cl:not (cl:null has-static))))
                       (rt:make-result-err st)))))))))

  (declare web-observability-configure
           ((eff:HasWeb :r) => Boolean * String * U32 -> (eff:Effect :r WebError Unit)))
  (define (web-observability-configure enabled? span-name max-concurrent-spans)
    "Configure `effect_server_web::observability::Observability` policy in `REGION_WEB`."
    (%web-ffi "web-observability-configure"
      (fn (rt-raw)
        (lisp (-> (Result I32 Unit)) (rt-raw enabled? span-name max-concurrent-spans)
          (rt:ffi-status
           (ffi:web-observability-configure rt-raw enabled? span-name max-concurrent-spans))))))

  (declare web-observability-status
           ((eff:HasWeb :r) => Void -> (eff:Effect :r WebError WebObservabilityStatus)))
  (define (web-observability-status)
    "Inspect active `effect_server_web::observability::Observability` policy status."
    (%web-ffi "web-observability-status"
      (fn (rt-raw)
        (let ((mk WebObservabilityStatus))
          (lisp (-> (Result I32 WebObservabilityStatus)) (rt-raw mk)
            (cl:multiple-value-bind (st enabled-p max-spans span-name)
                (ffi:web-observability-status rt-raw)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (coalton:call-coalton-function
                       mk (cl:not (cl:null enabled-p)) max-spans (cl:or span-name "")))
                     (rt:make-result-err st))))))))

  (declare web-dashboard-configure
           ((eff:HasWeb :r)
            => String * String * String * U64 * U64 * U32 * String
            -> (eff:Effect :r WebError Unit)))
  (define (web-dashboard-configure page-path live-path compat-path html-bytes sse-frame-bytes max-sessions required-role)
    "Configure `ProtectedDashboard`, `OperatorAccess`, and `PreparedDashboardOutput` in `REGION_WEB`."
    (do
      (eff:require-non-empty required-role
                             (WebInvalidConfig "web-dashboard-configure: required-role must not be empty"))
      (%web-ffi "web-dashboard-configure"
        (fn (rt-raw)
          (lisp (-> (Result I32 Unit))
                (rt-raw page-path live-path compat-path html-bytes sse-frame-bytes max-sessions required-role)
            (rt:ffi-status
             (ffi:web-dashboard-configure
              rt-raw page-path live-path compat-path html-bytes sse-frame-bytes max-sessions required-role)))))))

  (declare web-dashboard-check-access
           ((eff:HasWeb :r) => String -> (eff:Effect :r WebError WebDashboardAccess)))
  (define (web-dashboard-check-access role)
    "Evaluate `OperatorAccess` role check and capture current `ProtectedDashboard` snapshot + `FRAGMENT_TARGET`."
    (%web-ffi "web-dashboard-check-access"
      (fn (rt-raw)
        (let ((mk WebDashboardAccess)
              (mk-snap DiagnosticsSnapshot))
          (lisp (-> (Result I32 WebDashboardAccess)) (rt-raw role mk mk-snap)
            (cl:multiple-value-bind (st allowed-p target snap)
                (ffi:web-dashboard-check-access rt-raw role)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (coalton:call-coalton-function
                       mk
                       (cl:not (cl:null allowed-p))
                       (cl:or target "")
                       (coalton:call-coalton-function
                        mk-snap
                        (ffi:diagnostics-snapshot-timestamp-unix-ms snap)
                        (ffi:diagnostics-snapshot-process-id snap)
                        (cl:not (cl:null (ffi:diagnostics-snapshot-cpu-available snap)))
                        (ffi:diagnostics-snapshot-cpu-us snap)
                        (cl:not (cl:null (ffi:diagnostics-snapshot-peak-rss-available snap)))
                        (cl:not (cl:null (ffi:diagnostics-snapshot-working-set-available snap)))
                        (ffi:diagnostics-snapshot-peak-rss-bytes snap)
                        (ffi:diagnostics-snapshot-working-set-bytes snap)
                        (ffi:diagnostics-snapshot-active-operations snap)
                        (cl:not (cl:null (ffi:diagnostics-snapshot-gc-collections-available snap)))
                        (cl:not (cl:null (ffi:diagnostics-snapshot-managed-thread-pool-available snap))))))
                     (rt:make-result-err st))))))))

  (declare web-database-status
           ((eff:HasWeb :r) => U64 * Boolean -> (eff:Effect :r WebError WebDatabaseStatus)))
  (define (web-database-status pool-id prepared-readiness?)
    "Evaluate `effect_server_web::database::{readiness, readiness_prepared, sync_panel}` in `REGION_WEB`."
    (%web-ffi "web-database-status"
      (fn (rt-raw)
        (let ((mk WebDatabaseStatus))
          (lisp (-> (Result I32 WebDatabaseStatus)) (rt-raw pool-id prepared-readiness? mk)
            (cl:multiple-value-bind (st ready-p sync-p cdc mwal rwal sent recv)
                (ffi:web-database-status rt-raw pool-id :prepared-readiness prepared-readiness?)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (coalton:call-coalton-function
                       mk (cl:not (cl:null ready-p)) (cl:not (cl:null sync-p))
                       cdc mwal rwal sent recv))
                     (rt:make-result-err st))))))))

  (declare web-identity-stage-check
           ((eff:HasWeb :r) => WebIdentityStageKind * U32 * UFix * String
            -> (eff:Effect :r WebError Boolean)))
  (define (web-identity-stage-check stage-kind max-concurrent header-bytes header-value)
    "Evaluate `effect_server_web::identity` admitted verification stage against `header-value` in `REGION_WEB`."
    (let ((code (web-identity-stage-kind-code stage-kind)))
      (%web-ffi "web-identity-stage-check"
        (fn (rt-raw)
          (lisp (-> (Result I32 Boolean)) (rt-raw code max-concurrent header-bytes header-value)
            (cl:multiple-value-bind (st admitted-p)
                (ffi:web-identity-stage-check rt-raw code max-concurrent header-bytes header-value)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok (cl:not (cl:null admitted-p)))
                     (rt:make-result-err st))))))))

  (declare web-render-escaped-html
           ((eff:HasWeb :r) => String * String * String * UFix -> (eff:Effect :r WebError String)))
  (define (web-render-escaped-html prefix-markup escaped-text suffix-markup buffer-bytes)
    "Render escaped HTML (`PreparedHtmlWriter::write_text` + optional trusted prefix/suffix) into a regional `REGION_WEB` buffer."
    (do
      (eff:require (> buffer-bytes 0)
                   (WebInvalidArg "web-render-escaped-html: buffer-bytes must be >= 1"))
      (%web-ffi "web-render-escaped-html"
        (fn (rt-raw)
          (lisp (-> (Result I32 String))
                (rt-raw prefix-markup escaped-text suffix-markup buffer-bytes)
            (rt:ffi-result
             (ffi:web-render-escaped-html
              rt-raw escaped-text buffer-bytes
              :prefix-markup prefix-markup
              :suffix-markup suffix-markup))))))))
