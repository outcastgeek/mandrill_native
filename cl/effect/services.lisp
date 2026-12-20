;;;; cl/effect/services.lisp
;;;;
;;;; Runtime services: `Config`, bounded `Console`, Rust CSPRNG `Random`,
;;;; `Metric` (Prometheus counter forwarding + local gauges/histograms),
;;;; and composable `Layer :r-in :e :r-out` dependency injection.

(in-package #:effect)

;; `Config` (Process Env via Rust `crates/effect::config`) --------------------

(def-domain-error ConfigError (:message-fn config-error-message)
  (ConfigMissing      :string :message "missing config key: ")
  (ConfigInvalidValue :string :string)
  (ConfigRuntimeError RuntimeError))

(coalton-toplevel

  (declare config-get (HasConfig :r => String -> (Effect :r ConfigError (Optional String))))
  (define (config-get key)
    "Read env var `key` via Rust two-phase sizing (`None` if unset)."
    (do
      (require-non-empty key (ConfigInvalidValue key "config key must not be empty"))
      (rt-raw <- (asks-rt config-handle))
      (eff-map-error
       ConfigRuntimeError
       (from-ffi-rt-opt runtime-error-from-status rt-raw "config-get"
         (fn () (lisp (-> (Result I32 String)) (rt-raw key)
                  (rt:ffi-result (rt:ffi-config-env-get rt-raw key))))))))

  (declare config-required (HasConfig :r => String -> (Effect :r ConfigError String)))
  (define (config-required key)
    "Read required env var `key` via Rust two-phase sizing."
    (do
      (opt <- (config-get key))
      (eff-from-optional (fn () (ConfigMissing key)) opt)))

  (declare config-i64 (HasConfig :r => String -> (Effect :r ConfigError I64)))
  (define (config-i64 key)
    "Read required env var `key` via Rust two-phase sizing and parse strictly as signed 64-bit integer."
    (do
      (raw <- (config-required key))
      (match (parse-i64 raw)
        ((Some n) (eff-succeed n))
        ((None)   (eff-fail (ConfigInvalidValue key (cat "invalid signed 64-bit integer: " raw)))))))

  (declare config-bool (HasConfig :r => String -> (Effect :r ConfigError Boolean)))
  (define (config-bool key)
    "Read required env var `key` via Rust two-phase sizing and parse strictly as boolean (`true`/`1`/`yes` vs `false`/`0`/`no`)."
    (do
      (raw <- (config-required key))
      (let lc = (str:downcase (str-trim raw)))
      (cond
        ((or (== lc "true")  (== lc "1") (== lc "yes")) (eff-succeed True))
        ((or (== lc "false") (== lc "0") (== lc "no"))  (eff-succeed False))
        (True (eff-fail (ConfigInvalidValue key (cat "invalid boolean value: " raw)))))))

  (define (%collect-some-pairs xs acc)
    (match xs
      ((Nil) (reverse acc))
      ((Cons (Some pair) rest) (%collect-some-pairs rest (Cons pair acc)))
      ((Cons (None) rest)      (%collect-some-pairs rest acc))))

  (declare config-env-params (HasConfig :r => (List String) -> (Effect :r ConfigError Params)))
  (define (config-env-params keys)
    "Read `keys` from process environment via Rust two-phase sizing into ONE immutable `Params` ready for Malli `params-decode`."
    (eff-map
     (fn (opt-pairs) (params-from-pairs (%collect-some-pairs opt-pairs Nil)))
     (eff-for-each
      keys
      (fn (k)
        (eff-map (fn (opt) (map (fn (v) (Tuple k v)) opt))
                 (config-get k)))))))

;; Bounded `Console` ----------------------------------------------------------

(def-record ConsoleConfig (:accessors cl:nil)
  (:console-max-line-bytes :ufix))

(coalton-toplevel

  (declare console-config (UFix -> (Result RuntimeError ConsoleConfig)))
  (define (console-config max-line-bytes)
    "Construct a validated bounded `ConsoleConfig` (`max-line-bytes` >= 1)."
    (if (== max-line-bytes 0)
        (Err (RtInvalidConfig "console-config: max-line-bytes must be >= 1"))
        (Ok (ConsoleConfig max-line-bytes))))

  (declare %console-write (RawVal * ConsoleConfig * String -> (Effect :r RuntimeError Unit)))
  (define (%console-write stream-kw cfg line)
    (let ((limit (.console-max-line-bytes cfg)))
      (eff-try-sync
       (fn ()
         (let ((res (lisp (-> RawVal) (stream-kw line limit)
                      (rt:format-console-line stream-kw line limit))))
           (if (lisp (-> Boolean) (res) (cl:car res))
               (Ok Unit)
               (Err (RtMemoryUnderbudget (lisp (-> String) (res) (cl:cdr res))))))))))

  (declare console-write-line (ConsoleConfig * String -> (Effect :r RuntimeError Unit)))
  (define (console-write-line cfg line)  (%console-write (lisp (-> RawVal) () :stdout) cfg line))
  (declare console-write-error (ConsoleConfig * String -> (Effect :r RuntimeError Unit)))
  (define (console-write-error cfg line) (%console-write (lisp (-> RawVal) () :stderr) cfg line))

  ;; CSPRNG `Random` (Backed Strictly by Rust `mandrill-ffi:effect-random-*`)

  (declare random-bytes (HasRandom :r => UFix -> (Effect :r RuntimeError Octets)))
  (define (random-bytes count)
    (if (== count 0)
        (eff-succeed (octets-empty))
        (do
          (rt-raw <- (asks-rt random-handle))
          (from-ffi-rt runtime-error-from-status rt-raw "random-bytes"
            (fn () (lisp (-> (Result I32 Octets)) (rt-raw count)
                     (rt:ffi-result (rt:ffi-random-bytes rt-raw count)))))))))

(def-ffi-effect random-u64 (-> :u64)
  :cap HasRandom :handle random-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "random-u64"
  :lisp (rt:ffi-random-u64 rt-raw))

(def-ffi-effect random-range ((lo :u64) (hi :u64) -> :u64)
  :cap HasRandom :handle random-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "random-range"
  :validate ((require (< lo hi) (RtInvalidArg "random-range: lo must be strictly less than hi")))
  :lisp (rt:ffi-random-range rt-raw lo hi))

;; `Metric` (Backed Directly by Rust `MemoryMetricRecorder` + Local Readback) -

(def-record MetricCounter (:accessors cl:nil)
  (:mc-name  :string)
  (:mc-help  :string)
  (:mc-total (Ref :u64)))

(def-record MetricGauge (:accessors cl:nil)
  (:mg-name  :string)
  (:mg-value (Ref :f64)))

(def-record MetricHistogram (:accessors cl:nil)
  (:mh-name  :string)
  (:mh-state (Ref (:tuple :u64 :f64))))

(coalton-toplevel

  (declare random-hex (HasRandom :r => UFix -> (Effect :r RuntimeError String)))
  (define (random-hex byte-count) (eff-map octets->hex (random-bytes byte-count)))

  (declare metric-counter-make (String * String -> (Effect :r :e MetricCounter)))
  (define (metric-counter-make name help)
    (eff-map (fn (r) (MetricCounter name help r)) (ref-make 0)))

  (declare metric-counter-get (MetricCounter -> (Effect :r :e U64)))
  (define (metric-counter-get counter)
    (ref-get (.mc-total counter)))

  (declare metric-counter-inc (HasMetrics :r => MetricCounter * U64 -> (Effect :r RuntimeError U64)))
  (define (metric-counter-inc counter delta)
    "Increment `counter` by `delta` in Rust `MemoryMetricRecorder` (and Prometheus if web is active)."
    (do
      (rt-raw <- (asks-rt metrics-handle))
      (let name = (.mc-name counter))
      (let help = (.mc-help counter))
      (from-ffi-rt runtime-error-from-status rt-raw "metric-counter-inc"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw name delta)
                 (rt:ffi-status (rt:ffi-metric-counter-inc rt-raw name delta)))))
      (eff-catch-some
       (from-ffi-rt runtime-error-from-status rt-raw "web-prometheus-inc-counter"
         (fn () (lisp (-> (Result I32 Unit)) (rt-raw name help delta)
                  (rt:ffi-status (rt:ffi-web-prometheus-inc-counter rt-raw name help delta)))))
       (fn (err) (match err ((RtSubsystemDisabled _) (Some (eff-unit))) (_ None))))
      (ref-modify (.mc-total counter) (fn (cur) (let ((nxt (+ cur delta))) (Tuple nxt nxt))))))

  (declare metric-gauge-make (String * F64 -> (Effect :r :e MetricGauge)))
  (define (metric-gauge-make name initial) (eff-map (fn (r) (MetricGauge name r)) (ref-make initial)))

  (declare metric-gauge-set (HasMetrics :r => MetricGauge * F64 -> (Effect :r RuntimeError Unit)))
  (define (metric-gauge-set gauge val)
    "Set finite floating-point gauge `gauge` in Rust `MemoryMetricRecorder` and update local readback."
    (do
      (rt-raw <- (asks-rt metrics-handle))
      (let name = (.mg-name gauge))
      (from-ffi-rt runtime-error-from-status rt-raw "metric-gauge-set"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw name val)
                 (rt:ffi-status (rt:ffi-metric-gauge-set rt-raw name val)))))
      (ref-set (.mg-value gauge) val)))

  (declare metric-gauge-get (MetricGauge -> (Effect :r :e F64)))
  (define (metric-gauge-get gauge) (ref-get (.mg-value gauge)))

  (declare metric-histogram-make (String -> (Effect :r :e MetricHistogram)))
  (define (metric-histogram-make name)
    (eff-map (fn (r) (MetricHistogram name r)) (ref-make (Tuple 0 0.0d0))))

  (declare metric-histogram-observe (HasMetrics :r => MetricHistogram * F64 -> (Effect :r RuntimeError U64)))
  (define (metric-histogram-observe hist sample)
    "Observe finite `sample` in Rust `EffectOpsState` histogram (and `MemoryMetricRecorder`) and update local readback."
    (do
      (rt-raw <- (asks-rt metrics-handle))
      (let name = (.mh-name hist))
      (from-ffi-rt runtime-error-from-status rt-raw "metric-histogram-observe"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw name sample)
                 (rt:ffi-status (rt:ffi-metric-histogram-observe rt-raw name sample)))))
      (ref-modify (.mh-state hist)
                  (fn (pair)
                    (let ((next-cnt (+ (fst pair) 1))
                          (next-sum (+ (snd pair) sample)))
                      (Tuple next-cnt (Tuple next-cnt next-sum)))))))

  (declare metric-histogram-count (MetricHistogram -> (Effect :r :e U64)))
  (define (metric-histogram-count hist) (eff-map fst (ref-get (.mh-state hist))))

  (declare metric-histogram-sum (MetricHistogram -> (Effect :r :e F64)))
  (define (metric-histogram-sum hist) (eff-map snd (ref-get (.mh-state hist))))

  ;; Composable `Layer :r-in :e :r-out` Dependency Injection ------------------

  (define-type (Layer :r-in :e :r-out) (%Layer (Scope -> (Effect :r-in :e :r-out))))
  (declare layer-scoped ((Scope -> (Effect :r-in :e :r-out)) -> (Layer :r-in :e :r-out)))
  (define (layer-scoped f) (%Layer f))
  (define (%layer-fn l)    (match l ((%Layer f) f)))

  (declare layer-succeed (:r-out -> (Layer :r-in :e :r-out)))
  (define (layer-succeed svc) (%Layer (fn (_) (eff-succeed svc))))
  (declare layer-effect ((Effect :r-in :e :r-out) -> (Layer :r-in :e :r-out)))
  (define (layer-effect eff)  (%Layer (fn (_) eff)))

  (declare layer-compose ((Layer :r1 :e :r2) * (Layer :r2 :e :r3) -> (Layer :r1 :e :r3)))
  (define (layer-compose first-lyr second-lyr)
    (%Layer
     (fn (sc)
       (do
         (r2 <- ((%layer-fn first-lyr) sc))
         (eff-provide r2 ((%layer-fn second-lyr) sc))))))

  (declare layer-merge ((Layer :r-in :e :a) * (Layer :r-in :e :b) -> (Layer :r-in :e (Tuple :a :b))))
  (define (layer-merge left right)
    (%Layer (fn (sc) (eff-zip ((%layer-fn left) sc) ((%layer-fn right) sc)))))

  (declare layer-provide-scoped (Scope * (Layer :r-in :e :r-out) * (Effect :r-out :e :a) -> (Effect :r-in :e :a)))
  (define (layer-provide-scoped sc lyr program)
    (do
      (env-out <- ((%layer-fn lyr) sc))
      (eff-provide env-out program)))

  (declare layer-provide ((Layer :r-in :e :r-out) * (Effect :r-out :e :a) -> (Effect :r-in :e :a)))
  (define (layer-provide lyr program)
    (with-scope (fn (sc) (layer-provide-scoped sc lyr program)))))

;; Real OS Process Telemetry (`crates/effect_server_web::diagnostics::process`)

(def-record ProcessStats (:prefix process-stats)
  (:pid       :u32)
  (:rss-bytes :u64)
  (:cpu-us    :u64))

(coalton-toplevel

  (declare runtime-process-stats (Void -> (Effect :r RuntimeError ProcessStats)))
  (define (runtime-process-stats)
    "Query real OS process telemetry (PID, peak resident RSS bytes, cumulative user+sys CPU µs) via Rust."
    (let ((mk (the (U32 * U64 * U64 -> ProcessStats) ProcessStats)))
      (from-ffi runtime-error-from-status "runtime-process-stats"
        (fn ()
          (lisp (-> (Result I32 ProcessStats)) (mk)
            (cl:multiple-value-bind (st vals) (rt:ffi-runtime-process-stats)
              (cl:if (rt:ffi-status-ok-p st)
                     (rt:make-result-ok
                      (coalton:call-coalton-function mk (cl:first vals) (cl:second vals) (cl:third vals)))
                     (rt:make-result-err st)))))))))
