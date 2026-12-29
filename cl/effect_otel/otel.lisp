;;;; cl/effect_otel/otel.lisp
;;;;
;;;; Unified OpenTelemetry + structured tracing: W3C Trace Context Level 1 spans,
;;;; attributes, events, header propagation, trace-correlated diagnostic logs,
;;;; counter/histogram metrics forwarding, and async `EventRing` flush.

(in-package #:effect-otel)

;; Standalone OTel capability environment --------------------------------------

(eff:def-env OtelRuntimeEnv ()
  :ctor make-otel-runtime-env
  :capabilities (:runtime :otel :tracing :metrics :cancellation))

;; OpenTelemetry enums ---------------------------------------------------------

(eff:def-enum OtelSpanKind (:prefix otel-span-kind :code-type :u32)
  (SpanInternal :code ffi:+mandrill-otel-span-internal+)
  (SpanServer   :code ffi:+mandrill-otel-span-server+)
  (SpanClient   :code ffi:+mandrill-otel-span-client+)
  (SpanProducer :code ffi:+mandrill-otel-span-producer+)
  (SpanConsumer :code ffi:+mandrill-otel-span-consumer+))

(eff:def-enum OtelLogLevel (:prefix otel-log-level :ord cl:t :code-type :u32
                            :to-string otel-log-level-name
                            :from-string otel-log-level-from-string
                            :sql cl:nil :html cl:nil)
  (OtelLogTrace "TRACE" :code ffi:+mandrill-otel-log-trace+)
  (OtelLogDebug "DEBUG" :code ffi:+mandrill-otel-log-debug+)
  (OtelLogInfo  "INFO"  :code ffi:+mandrill-otel-log-info+)
  (OtelLogWarn  "WARN"  :code ffi:+mandrill-otel-log-warn+)
  (OtelLogError "ERROR" :code ffi:+mandrill-otel-log-error+))

(eff:def-enum OtelSpanStatus (:prefix otel-span-status :code-type :i32)
  (SpanStatusOk    :code ffi:+mandrill-status-ok+)
  (SpanStatusError :code ffi:+mandrill-status-internal-defect+))

(eff:def-enum OtelLogRouting (:prefix otel-log-routing :code-type :u32
                              :to-string otel-log-routing-name
                              :from-string otel-log-routing-from-string
                              :sql cl:nil :html cl:nil)
  (LogRoutingNativeEventsAsLogs "native-events-as-logs" :code ffi:+mandrill-otel-log-routing-native-events+)
  (LogRoutingEffectLogsOnly     "effect-logs-only"      :code ffi:+mandrill-otel-log-routing-effect-logs-only+))

(eff:def-enum OtelExporterKind (:prefix otel-exporter-kind :code-type :u32
                                :to-string otel-exporter-kind-name
                                :from-string otel-exporter-kind-from-string
                                :sql cl:nil :html cl:nil)
  (ExporterRingOnly "ring-only" :code ffi:+mandrill-otel-exporter-ring-only+)
  (ExporterConsole  "console"   :code ffi:+mandrill-otel-exporter-console+)
  (ExporterJson     "json"      :code ffi:+mandrill-otel-exporter-json+)
  (ExporterOtlp     "otlp"      :code ffi:+mandrill-otel-exporter-otlp+))

(eff:def-enum OtelLatencyUnit (:prefix otel-latency-unit :code-type :u32
                               :to-string otel-latency-unit-name
                               :from-string otel-latency-unit-from-string
                               :sql cl:nil :html cl:nil)
  (LatencyNs   "ns" :code ffi:+mandrill-otel-latency-ns+)
  (LatencyUs   "us" :code ffi:+mandrill-otel-latency-us+)
  (LatencyMs   "ms" :code ffi:+mandrill-otel-latency-ms+)
  (LatencySecs "s"  :code ffi:+mandrill-otel-latency-secs+))

(eff:def-enum OtelMetricKind (:prefix otel-metric-kind :code-type :u32 :sql cl:nil :html cl:nil)
  (MetricCounterU64   :code ffi:+mandrill-otel-metric-counter-u64+)
  (MetricUpDownI64    :code ffi:+mandrill-otel-metric-up-down-i64+)
  (MetricGaugeI64     :code ffi:+mandrill-otel-metric-gauge-i64+)
  (MetricGaugeF64     :code ffi:+mandrill-otel-metric-gauge-f64+)
  (MetricHistogramF64 :code ffi:+mandrill-otel-metric-histogram-f64+)
  (MetricLatencyMs    :code ffi:+mandrill-otel-metric-latency-ms+))

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %resolve-span-kind-form (kind context)
    (cl:case kind
      (:internal 'SpanInternal)
      (:server   'SpanServer)
      (:client   'SpanClient)
      (:producer 'SpanProducer)
      (:consumer 'SpanConsumer)
      (cl:otherwise
       (cl:if (cl:keywordp kind)
              (cl:error "~A: unknown span kind ~S (expected :internal :server :client :producer :consumer)"
                        context kind)
              kind))))

  (cl:defun %resolve-log-level-form (level context)
    (cl:case level
      (:trace 'OtelLogTrace)
      (:debug 'OtelLogDebug)
      (:info  'OtelLogInfo)
      (:warn  'OtelLogWarn)
      (:error 'OtelLogError)
      (cl:otherwise
       (cl:if (cl:keywordp level)
              (cl:error "~A: unknown log level ~S (expected :trace :debug :info :warn :error)"
                        context level)
              level))))

  (cl:defun %resolve-log-routing-form (routing context)
    (cl:case routing
      (:native-events-as-logs 'LogRoutingNativeEventsAsLogs)
      (:effect-logs-only      'LogRoutingEffectLogsOnly)
      (cl:otherwise
       (cl:if (cl:keywordp routing)
              (cl:error "~A: unknown log routing ~S (expected :native-events-as-logs :effect-logs-only)"
                        context routing)
              routing))))

  (cl:defun %resolve-exporter-kind-form (exporter context)
    (cl:case exporter
      (:ring-only 'ExporterRingOnly)
      (:console   'ExporterConsole)
      (:json      'ExporterJson)
      (:otlp      'ExporterOtlp)
      (cl:otherwise
       (cl:if (cl:keywordp exporter)
              (cl:error "~A: unknown exporter ~S (expected :ring-only :console :json :otlp)"
                        context exporter)
              exporter))))

  (cl:defun %resolve-otel-bool-form (v)
    (cl:cond
      ((cl:or (cl:eq v cl:t) (cl:eq v :true) (cl:eq v 'coalton:True))   'coalton:True)
      ((cl:or (cl:null v) (cl:eq v :false) (cl:eq v 'coalton:False))    'coalton:False)
      (cl:t v)))

  (cl:defun %resolve-parent-traceparent-form (parent)
    (cl:cond
      ((cl:null parent)    'coalton-prelude:None)
      ((cl:stringp parent) `(coalton-prelude:Some ,parent))
      (cl:t                parent)))

  (cl:defun %validate-span-name-literal (name context)
    (cl:when (cl:stringp name)
      (cl:unless (cl:and (cl:plusp (cl:length name))
                         (cl:eq (fk:route-tracing-metadata :native-events-as-logs cl:t name)
                                :trace-layer))
        (cl:error "~A: span name ~S rejected by ACL2 route-tracing-metadata" context name))))

  (cl:defun %resolve-strict-log-level (level context)
    (cl:case level
      (:trace 'OtelLogTrace)
      (:debug 'OtelLogDebug)
      (:info  'OtelLogInfo)
      (:warn  'OtelLogWarn)
      (:error 'OtelLogError)
      (cl:otherwise
       (cl:error "~A: level must be one of :trace :debug :info :warn :error, got ~S"
                 context level))))

  (cl:defun %resolve-metric-kind (kind context)
    (cl:case kind
      (:count     'MetricCounterU64)
      (:up-down   'MetricUpDownI64)
      (:gauge     'MetricGaugeI64)
      (:gauge-f64 'MetricGaugeF64)
      (:histogram 'MetricHistogramF64)
      (:latency   'MetricLatencyMs)
      (cl:otherwise
       (cl:error "~A: kind must be one of :count :up-down :gauge :gauge-f64 :histogram :latency, got ~S"
                 context kind))))

  (cl:defun %resolve-latency-unit (unit context)
    (cl:case unit
      (:ns 'LatencyNs)
      (:us 'LatencyUs)
      (:ms 'LatencyMs)
      (:s  'LatencySecs)
      (cl:otherwise
       (cl:error "~A: :unit must be one of :ns :us :ms :s, got ~S" context unit)))))

;; Runtime telemetry configuration, tracing options, & in-flight op records ----

(eff:def-record OtelRuntimeConfig (:eq cl:t)
  (:orc-service-name           :string          :accessor otel-config-service-name)
  (:orc-filter-directives      :string          :accessor otel-config-filter-directives)
  (:orc-otlp-endpoint          :string          :accessor otel-config-otlp-endpoint)
  (:orc-log-routing            OtelLogRouting   :accessor otel-config-log-routing)
  (:orc-exporter-kind          OtelExporterKind :accessor otel-config-exporter-kind)
  (:orc-shutdown-budget-ms     :u64             :accessor otel-config-shutdown-budget-ms)
  (:orc-batch-queue            :u32             :accessor otel-config-batch-queue)
  (:orc-batch-size             :u32             :accessor otel-config-batch-size)
  (:orc-trace-event-ring?      :bool            :accessor otel-config-trace-event-ring?)
  (:orc-console-output?        :bool            :accessor otel-config-console-output?)
  (:orc-json-format?           :bool            :accessor otel-config-json-format?)
  (:orc-flush-before-shutdown? :bool            :accessor otel-config-flush-before-shutdown?))

(rt:defmacro! otel-config (cl:&key (service-name "mandrill")
                                  (log-filter "")
                                  (otlp-endpoint "")
                                  (log-routing :native-events-as-logs)
                                  (exporter :ring-only)
                                  (shutdown-budget-ms ffi:+default-otel-shutdown-budget-ms+)
                                  (batch-queue ffi:+default-otel-batch-queue+)
                                  (batch-size ffi:+default-otel-batch-size+)
                                  (trace-event-ring 'coalton:False)
                                  (console-output 'coalton:False)
                                  (json-format 'coalton:False)
                                  (flush-before-shutdown 'coalton:True))
  "Plain immutable data builder for `OtelRuntimeConfig` (validated fail-closed by
   `validate-otel-config` and `otel-configure-runtime`)."
  `(OtelRuntimeConfig
    ,service-name
    ,log-filter
    ,otlp-endpoint
    ,(%resolve-log-routing-form log-routing "otel-config")
    ,(%resolve-exporter-kind-form exporter "otel-config")
    ,shutdown-budget-ms
    ,batch-queue
    ,batch-size
    ,(%resolve-otel-bool-form trace-event-ring)
    ,(%resolve-otel-bool-form console-output)
    ,(%resolve-otel-bool-form json-format)
    ,(%resolve-otel-bool-form flush-before-shutdown)))

(eff:def-record OtelTracingOptions (:eq cl:t)
  (:oto-filter-directives :string :accessor otel-tracing-options-filter)
  (:oto-trace-event-ring? :bool   :accessor otel-tracing-options-trace-event-ring?)
  (:oto-console-output?   :bool   :accessor otel-tracing-options-console-output?)
  (:oto-json-format?      :bool   :accessor otel-tracing-options-json-format?))

(rt:defmacro! otel-tracing-options (filter-directives
                                   cl:&key (trace-event-ring 'coalton:False)
                                           (console-output 'coalton:False)
                                           (json-format 'coalton:False))
  "Data-driven builder for `OtelTracingOptions` (`trace-event-ring`, `console-output`, `json-format`)."
  `(OtelTracingOptions ,filter-directives
                       ,(%resolve-otel-bool-form trace-event-ring)
                       ,(%resolve-otel-bool-form console-output)
                       ,(%resolve-otel-bool-form json-format)))

(eff:def-record InFlightOpRecord (:eq cl:t)
  (:ifo-op-id       :u64    :accessor inflight-op-id)
  (:ifo-subsystem   :string :accessor inflight-op-subsystem)
  (:ifo-label       :string :accessor inflight-op-label)
  (:ifo-resource-id :u64    :accessor inflight-op-resource-id)
  (:ifo-age-ms      :u64    :accessor inflight-op-age-ms)
  (:ifo-trace-id    :string :accessor inflight-op-trace-id)
  (:ifo-span-id     :string :accessor inflight-op-span-id))

(cl:defun %inflight-subsystem-keyword (sub-str)
  "Map a Rust `EventRing` subsystem label onto its ACL2 Domain 15 `ert-subsystem-p` keyword."
  (cl:cond
    ((cl:string= sub-str "runtime")    :runtime)
    ((cl:string= sub-str "memory")     :memory)
    ((cl:string= sub-str "effect")     :effect)
    ((cl:string= sub-str "tokio")      :tokio)
    ((cl:string= sub-str "rayon")      :rayon)
    ((cl:string= sub-str "server")     :server)
    ((cl:string= sub-str "sql")        :sql)
    ((cl:or (cl:string= sub-str "sql-tx") (cl:string= sub-str "sql_tx")) :sql-tx)
    ((cl:string= sub-str "identity")   :identity)
    ((cl:string= sub-str "web")        :web)
    ((cl:string= sub-str "cms")        :cms)
    ((cl:string= sub-str "html")       :html)
    ((cl:string= sub-str "otel")       :otel)
    ((cl:or (cl:string= sub-str "http")
            (cl:string= sub-str "http-live")
            (cl:string= sub-str "http_live")) :http-live)
    ((cl:or (cl:string= sub-str "http-synth") (cl:string= sub-str "http_synth")) :http-synth)
    ((cl:or (cl:string= sub-str "http-client") (cl:string= sub-str "http_client")) :http-client)
    ((cl:string= sub-str "ws")         :ws)
    ((cl:string= sub-str "cache")      :cache)
    (cl:t cl:nil)))

(cl:defun %parse-hex-u64-slice (s start end)
  (cl:if (cl:and (cl:stringp s) (cl:<= end (cl:length s)) (cl:< start end))
         (cl:let ((n (cl:parse-integer s :start start :end end :radix 16 :junk-allowed cl:t)))
           (cl:if (cl:and (cl:integerp n) (cl:>= n 0)) n 0))
         0))

(cl:defun %parse-inflight-tsv-rows (raw mk-rec)
  "Decode TSV rows `(op-id subsystem label resource-id age-ms [trace-id span-id])` into Coalton
`(List InFlightOpRecord)`, validating EventRing depth & W3C trace context invariants via
ACL2 Domain 15 `mandrill-formal-kernels:ert-*`."
  (cl:let ((acc (coalton:coalton coalton:Nil))
           (rows cl:nil)
           (ert-st (fk:ert-initial-state))
           (len (cl:length raw))
           (pos 0))
    (cl:labels ((split-tabs (line)
                  (cl:let ((cols cl:nil) (s 0) (n (cl:length line)))
                    (cl:loop :while (cl:<= s n) :do
                      (cl:let ((tab (cl:position #\Tab line :start s)))
                        (cl:if tab
                               (cl:progn (cl:push (cl:subseq line s tab) cols)
                                         (cl:setf s (cl:1+ tab)))
                               (cl:progn (cl:push (cl:subseq line s n) cols)
                                         (cl:return)))))
                    (cl:nreverse cols)))
                (parse-u64 (s)
                  (cl:let ((n (cl:and (cl:stringp s) (cl:plusp (cl:length s))
                                      (cl:parse-integer s :junk-allowed cl:t))))
                    (cl:if (cl:and (cl:integerp n) (cl:>= n 0)) n 0))))
      (cl:loop :while (cl:< pos len) :do
        (cl:let* ((nl (cl:or (cl:position #\Newline raw :start pos) len))
                  (end (cl:if (cl:and (cl:> nl pos) (cl:char= (cl:char raw (cl:1- nl)) #\Return))
                              (cl:1- nl)
                              nl))
                  (line (cl:subseq raw pos end)))
          (cl:setf pos (cl:1+ nl))
          (cl:when (cl:and (cl:plusp (cl:length line))
                           (cl:not (cl:and (cl:>= (cl:length line) 11)
                                           (cl:string= line "ring_depth=" :end1 11))))
            (cl:let ((cols (split-tabs line)))
              (cl:when (cl:>= (cl:length cols) 5)
                (cl:let* ((op-id (parse-u64 (cl:nth 0 cols)))
                          (sub-str (cl:or (cl:nth 1 cols) ""))
                          (lbl-str (cl:or (cl:nth 2 cols) ""))
                          (res-id (parse-u64 (cl:nth 3 cols)))
                          (age-ms (parse-u64 (cl:nth 4 cols)))
                          (tid-str (cl:or (cl:nth 5 cols) ""))
                          (sid-str (cl:or (cl:nth 6 cols) ""))
                          (sub-kw (%inflight-subsystem-keyword sub-str))
                          (t-hi (cl:if (cl:= (cl:length tid-str) 32)
                                       (%parse-hex-u64-slice tid-str 0 16)
                                       0))
                          (t-lo (cl:if (cl:= (cl:length tid-str) 32)
                                       (%parse-hex-u64-slice tid-str 16 32)
                                       0))
                          (s-id (cl:if (cl:plusp (cl:length sid-str))
                                       (%parse-hex-u64-slice sid-str 0 (cl:length sid-str))
                                       0))
                          (tc (fk:make-ert-trace-ctx t-hi t-lo s-id)))
                  (cl:when (cl:and (cl:> op-id 0)
                                   (fk:ert-subsystem-p sub-kw)
                                   (fk:ert-trace-ctx-p tc))
                    (cl:let* ((ert-ev (cl:list op-id sub-kw 0 0 res-id 0 cl:nil tc))
                              (verified-tc (fk:ert-event-trace-ctx ert-ev))
                              (sub-res (fk:ert-submit-op ert-st op-id sub-kw res-id verified-tc cl:nil)))
                      (cl:when (cl:eq (cl:first sub-res) :ok)
                        (cl:setf ert-st (cl:second sub-res)))))
                  (cl:push (coalton:call-coalton-function
                            mk-rec op-id sub-str lbl-str res-id age-ms tid-str sid-str)
                           rows)))))))
      (cl:unless (fk:ert-ring-depth-valid-p ert-st)
        (cl:error "EventRing in-flight snapshot violated ACL2 ert-ring-depth-valid-p"))
      (cl:dolist (rec rows acc)
        (cl:setf acc (coalton:call-coalton-function coalton:Cons rec acc))))))

(coalton-toplevel

  (declare validate-otel-config (OtelRuntimeConfig -> (Result eff:RuntimeError OtelRuntimeConfig)))
  (define (validate-otel-config cfg)
    "Validate `OtelRuntimeConfig` against all ACL2 Domain 14 telemetry, batch, shutdown, and OTLP endpoint invariants."
    (let ((service-name (.orc-service-name cfg))
          (filter-directives (.orc-filter-directives cfg))
          (otlp-endpoint (.orc-otlp-endpoint cfg))
          (lr-name (otel-log-routing-name (.orc-log-routing cfg)))
          (ex-name (otel-exporter-kind-name (.orc-exporter-kind cfg)))
          (shutdown-budget-ms (.orc-shutdown-budget-ms cfg))
          (batch-queue (.orc-batch-queue cfg))
          (batch-size (.orc-batch-size cfg))
          (flush-before-shutdown? (.orc-flush-before-shutdown? cfg))
          (mk-ok  (the (OtelRuntimeConfig -> (Result eff:RuntimeError OtelRuntimeConfig)) Ok))
          (mk-err (the (String -> (Result eff:RuntimeError OtelRuntimeConfig))
                       (fn (m) (Err (eff:RtInvalidConfig m))))))
      (lisp (-> (Result eff:RuntimeError OtelRuntimeConfig))
            (service-name filter-directives otlp-endpoint lr-name ex-name shutdown-budget-ms
             batch-queue batch-size flush-before-shutdown? cfg mk-ok mk-err)
        (cl:let* ((lr-kw (cl:intern (cl:string-upcase lr-name) "KEYWORD"))
                  (ex-kw (cl:intern (cl:string-upcase ex-name) "KEYWORD"))
                  (ep-check (fk:validate-otlp-exporter-endpoint ex-kw otlp-endpoint))
                  (batch-traces (fk:validate-batch-limits
                                 :traces
                                 batch-queue
                                 batch-size
                                 ffi:+default-otel-record-bytes+
                                 ffi:+default-otel-metric-interval-ms+
                                 shutdown-budget-ms
                                 ffi:+default-otel-max-concurrent-exports+))
                  (batch-logs (fk:validate-batch-limits
                               :logs
                               batch-queue
                               batch-size
                               ffi:+default-otel-record-bytes+
                               ffi:+default-otel-metric-interval-ms+
                               shutdown-budget-ms
                               ffi:+default-otel-max-concurrent-exports+))
                  (shutdown-check (fk:validate-shutdown-policy
                                   shutdown-budget-ms
                                   (cl:if flush-before-shutdown? cl:t cl:nil)))
                  (check (fk:validate-telemetry-config
                          service-name
                          filter-directives
                          lr-kw
                          ex-kw
                          shutdown-budget-ms
                          batch-queue
                          batch-size
                          ffi:+default-otel-record-bytes+
                          ffi:+default-otel-max-concurrent-exports+
                          ffi:+default-otel-metric-interval-ms+
                          ffi:+default-otel-metric-series+)))
          (cl:cond
            ((cl:not (cl:eq (cl:first ep-check) :ok))
             (coalton:call-coalton-function
              mk-err
              (cl:format cl:nil "Invalid OTLP endpoint (~S)" (cl:second ep-check))))
            ((cl:not (cl:eq (cl:first batch-traces) :ok))
             (coalton:call-coalton-function
              mk-err
              (cl:format cl:nil "Invalid OTel trace batch limits (~S)" (cl:second batch-traces))))
            ((cl:not (cl:eq (cl:first batch-logs) :ok))
             (coalton:call-coalton-function
              mk-err
              (cl:format cl:nil "Invalid OTel log batch limits (~S)" (cl:second batch-logs))))
            ((cl:not (cl:eq (cl:first shutdown-check) :ok))
             (coalton:call-coalton-function
              mk-err
              (cl:format cl:nil "Invalid OTel shutdown policy (~S)" (cl:second shutdown-check))))
            ((cl:eq (cl:first check) :ok)
             (coalton:call-coalton-function mk-ok cfg))
            (cl:t
             (coalton:call-coalton-function
              mk-err
              (cl:format cl:nil "Invalid OTel runtime config (~S)" (cl:second check)))))))))

  (declare %validate-otel-runtime-config (OtelRuntimeConfig -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (%validate-otel-runtime-config cfg)
    (eff:eff-void (eff:eff-from-result (validate-otel-config cfg))))

  (declare %validate-filter-directives (String -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (%validate-filter-directives raw)
    (let ((mk-ok  (the (Unit -> (Result eff:RuntimeError Unit)) Ok))
          (mk-err (the (String -> (Result eff:RuntimeError Unit))
                       (fn (m) (Err (eff:RtInvalidArg m))))))
      (eff:eff-from-result
       (lisp (-> (Result eff:RuntimeError Unit)) (raw mk-ok mk-err)
         (cl:let* ((initial-state (cl:cons :off cl:nil))
                   (reloaded (fk:reload-filter-atomic initial-state raw)))
           (cl:if (cl:eq (cl:first reloaded) :ok)
                  (coalton:call-coalton-function mk-ok coalton:Unit)
                  (coalton:call-coalton-function
                   mk-err
                   (cl:format cl:nil "Invalid tracing filter directives ~S" raw))))))))

  (declare %validate-log-dispatch (OtelLogLevel * String -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (%validate-log-dispatch level target)
    (let ((lvl-name (otel-log-level-name level)))
      (eff:require
       (lisp (-> Boolean) (lvl-name target)
         (cl:let ((lvl-kw (cl:intern (cl:string-upcase lvl-name) "KEYWORD")))
           (cl:and (cl:eq (fk:route-tracing-metadata :native-events-as-logs cl:nil target)
                          :log-bridge)
                   (cl:not (cl:null (fk:filter-allows-p cl:nil :trace target lvl-kw))))))
       (eff:RtInvalidArg "otel-log: rejected by ACL2 route-tracing-metadata / filter-allows-p")))))

;; W3C Trace Context Level 1 propagation & attributes --------------------------

(eff:def-record TraceContext (:eq cl:t)
  (:w3c-trace-id-hi :u64    :accessor trace-context-trace-id-hi)
  (:w3c-trace-id-lo :u64    :accessor trace-context-trace-id-lo)
  (:w3c-span-id     :u64    :accessor trace-context-span-id)
  (:w3c-traceparent :string :accessor trace-context-traceparent))

(coalton-toplevel

  (declare trace-context-present? (TraceContext -> Boolean))
  (define (trace-context-present? ctx)
    (or (> (.w3c-trace-id-hi ctx) 0) (> (.w3c-trace-id-lo ctx) 0)))

  (declare trace-context-trace-id-hex (TraceContext -> String))
  (define (trace-context-trace-id-hex ctx)
    (let ((hi (.w3c-trace-id-hi ctx))
          (lo (.w3c-trace-id-lo ctx)))
      (lisp (-> String) (hi lo) (cl:format cl:nil "~(~16,'0x~16,'0x~)" hi lo))))

  (declare trace-context-span-id-hex (TraceContext -> String))
  (define (trace-context-span-id-hex ctx)
    (let ((sid (.w3c-span-id ctx)))
      (lisp (-> String) (sid) (cl:format cl:nil "~(~16,'0x~)" sid))))

  (declare traceparent-header-name (Void -> String))
  (define (traceparent-header-name) "traceparent")

  (declare %trace-context-canonical-traceparent (TraceContext -> String))
  (define (%trace-context-canonical-traceparent ctx)
    (let ((tp (.w3c-traceparent ctx))
          (hi (.w3c-trace-id-hi ctx))
          (lo (.w3c-trace-id-lo ctx))
          (sid (.w3c-span-id ctx)))
      (if (eff:str-empty? tp)
          (lisp (-> String) (hi lo sid tp)
            (cl:let ((formatted (fk:format-traceparent-bytes hi lo sid 0)))
              (cl:if (cl:eq (cl:first formatted) :ok)
                     (cl:second formatted)
                     tp)))
          tp)))

  (declare trace-context-header (TraceContext -> (Tuple String String)))
  (define (trace-context-header ctx)
    (Tuple (traceparent-header-name) (%trace-context-canonical-traceparent ctx)))

  (declare trace-context-http-header (TraceContext -> eff:HttpHeader))
  (define (trace-context-http-header ctx)
    (eff:make-http-header (traceparent-header-name) (%trace-context-canonical-traceparent ctx)))

  (declare validate-traceparent (String -> (Result eff:RuntimeError String)))
  (define (validate-traceparent raw)
    "Validate W3C Trace Context Level 1 `traceparent` header via ACL2 Domain 14 kernel & Rust `mandrill_otel_validate_traceparent`."
    (let ((mk-ok  (the (String -> (Result eff:RuntimeError String)) Ok))
          (mk-err (the (String -> (Result eff:RuntimeError String)) (fn (m) (Err (eff:RtInvalidArg m))))))
      (lisp (-> (Result eff:RuntimeError String)) (raw mk-ok mk-err)
        (cl:let ((acl2-res (fk:validate-traceparent-bytes raw)))
          (cl:if (cl:not (cl:eq (cl:first acl2-res) :ok))
                 (coalton:call-coalton-function mk-err "Invalid W3C traceparent header")
                 (cl:multiple-value-bind (st canonical) (ffi:otel-validate-traceparent raw)
                   (cl:if (cl:zerop st)
                          (coalton:call-coalton-function mk-ok canonical)
                          (coalton:call-coalton-function mk-err "Invalid W3C traceparent header")))))))))

(eff:def-record OtelAttribute (:eq cl:t :make make-otel-attr)
  (:oa-key   :string :accessor otel-attr-key)
  (:oa-value :string :accessor otel-attr-value))

(rt:defmacro! otel-attrs (cl:&rest kv-pairs)
  "Data-driven list builder for `OtelAttribute`: `(otel:otel-attrs :http.route \"/orders\" :app.name \"cafe\")`."
  (cl:unless (cl:evenp (cl:length kv-pairs))
    (cl:error "otel-attrs expects an even list of key/value pairs, got ~S" kv-pairs))
  (cl:if (cl:null kv-pairs)
         'coalton:Nil
         `(coalton:make-list
           ,@(cl:loop :for (k v) :on kv-pairs :by #'cl:cddr
                      :collect `(make-otel-attr ,(cl:if (cl:keywordp k)
                                                        (cl:substitute #\_ #\- (cl:string-downcase (cl:symbol-name k)))
                                                        k)
                                                ,v)))))

(coalton-toplevel

  (declare otel-attr-bool (String * Boolean -> OtelAttribute))
  (define (otel-attr-bool key val) (OtelAttribute key (if val "true" "false")))
  (declare otel-attr-i64 (String * I64 -> OtelAttribute))
  (define (otel-attr-i64 key val) (OtelAttribute key (eff:i64->string val)))
  (declare otel-attr-u64 (String * U64 -> OtelAttribute))
  (define (otel-attr-u64 key val) (OtelAttribute key (eff:u64->string val))))

;; `OtelSpanOptions` & live `OtelSpan` -----------------------------------------

(eff:def-record OtelSpanOptions ()
  (:osp-name               :string        :accessor otel-span-options-name)
  (:osp-parent-traceparent (:opt :string) :accessor otel-span-options-parent)
  (:osp-kind               OtelSpanKind   :accessor otel-span-options-kind)
  (:osp-log-level          OtelLogLevel   :accessor otel-span-options-log-level))

(rt:defmacro! span-opts (name cl:&key (kind :internal) (parent 'coalton-prelude:None) (level :info))
  "Plain immutable data builder for `OtelSpanOptions`:
     (otel:span-opts \"cafe.http\" :kind :server :parent inbound-tp :level :info)"
  (%validate-span-name-literal name "span-opts")
  `(OtelSpanOptions ,name
                    ,(%resolve-parent-traceparent-form parent)
                    ,(%resolve-span-kind-form kind "span-opts")
                    ,(%resolve-log-level-form level "span-opts")))

(eff:def-record OtelSpan ()
  (:os-rt          eff:RuntimeHandle :accessor %otel-span-rt)
  (:os-handle      :u64              :accessor otel-span-handle)
  (:os-name        :string           :accessor otel-span-name)
  (:os-kind        OtelSpanKind      :accessor otel-span-kind)
  (:os-log-level   OtelLogLevel      :accessor otel-span-log-level)
  (:os-trace-id-hi :u64              :accessor otel-span-trace-id-hi)
  (:os-trace-id-lo :u64              :accessor otel-span-trace-id-lo)
  (:os-span-id     :u64              :accessor otel-span-id))

;; Span FFI operations via `def-ffi-effect :from-handle` -----------------------

(eff:def-ffi-effect otel-span-set-attr ((sp OtelSpan) (key :string) (value :string) -> :unit)
  :from-handle (sp .os-rt)
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-span-set-attr" :status cl:t
  :validate ((eff:require-non-empty key (eff:RtInvalidArg "otel-span-set-attr: key must not be empty")))
  :let-binds ((handle (.os-handle sp)))
  :lisp (ffi:otel-span-set-attr rt-raw handle key value))

(eff:def-ffi-effect otel-span-set-attr-bool ((sp OtelSpan) (key :string) (value :bool) -> :unit)
  :from-handle (sp .os-rt)
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-span-set-attr-bool" :status cl:t
  :validate ((eff:require-non-empty key (eff:RtInvalidArg "otel-span-set-attr-bool: key must not be empty")))
  :let-binds ((handle (.os-handle sp)))
  :lisp (ffi:otel-span-set-attr-typed rt-raw handle key ffi:+mandrill-otel-attr-bool+
                                      :i64-val (cl:if value 1 0)))

(eff:def-ffi-effect otel-span-set-attr-i64 ((sp OtelSpan) (key :string) (value :i64) -> :unit)
  :from-handle (sp .os-rt)
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-span-set-attr-i64" :status cl:t
  :validate ((eff:require-non-empty key (eff:RtInvalidArg "otel-span-set-attr-i64: key must not be empty")))
  :let-binds ((handle (.os-handle sp)))
  :lisp (ffi:otel-span-set-attr-typed rt-raw handle key ffi:+mandrill-otel-attr-i64+
                                      :i64-val value))

(eff:def-ffi-effect otel-span-set-attr-f64 ((sp OtelSpan) (key :string) (value :f64) -> :unit)
  :from-handle (sp .os-rt)
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-span-set-attr-f64" :status cl:t
  :validate ((eff:require-non-empty key (eff:RtInvalidArg "otel-span-set-attr-f64: key must not be empty")))
  :let-binds ((handle (.os-handle sp)))
  :lisp (ffi:otel-span-set-attr-typed rt-raw handle key ffi:+mandrill-otel-attr-f64+
                                      :f64-val value))

(eff:def-ffi-effect otel-span-set-status ((sp OtelSpan) (status OtelSpanStatus) (message :string) -> :unit)
  :from-handle (sp .os-rt)
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-span-set-status" :status cl:t
  :let-binds ((handle (.os-handle sp))
              (is-err? (== status SpanStatusError)))
  :lisp (ffi:otel-span-set-status rt-raw handle is-err? message))

(eff:def-ffi-effect otel-span-add-link ((sp OtelSpan) (linked-traceparent :string) -> :unit)
  :from-handle (sp .os-rt)
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-span-add-link" :status cl:t
  :validate ((eff:eff-void (eff:eff-from-result (validate-traceparent linked-traceparent))))
  :let-binds ((handle (.os-handle sp)))
  :lisp (ffi:otel-span-add-link rt-raw handle linked-traceparent))

(eff:def-ffi-effect otel-span-add-event ((sp OtelSpan) (event-name :string) -> :unit)
  :from-handle (sp .os-rt)
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-span-add-event" :status cl:t
  :validate ((eff:require-non-empty event-name (eff:RtInvalidArg "otel-span-add-event: event-name must not be empty")))
  :let-binds ((handle (.os-handle sp)))
  :lisp (ffi:otel-span-add-event rt-raw handle event-name))

(eff:def-ffi-effect otel-span-traceparent ((sp OtelSpan) -> :string)
  :from-handle (sp .os-rt)
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-span-traceparent"
  :let-binds ((handle (.os-handle sp)))
  :lisp (ffi:otel-span-traceparent rt-raw handle))

(eff:def-ffi-effect otel-span-end ((sp OtelSpan) (status OtelSpanStatus) -> :unit)
  :from-handle (sp .os-rt)
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-span-end" :status cl:t
  :let-binds ((handle (.os-handle sp))
              (code (otel-span-status-code status)))
  :lisp (ffi:otel-span-end rt-raw handle :status-code code))

(coalton-toplevel

  ;; Span operations & deterministic 5-channel `Exit` brackets -----------------

  (declare otel-span-correlated? (OtelSpan -> Boolean))
  (define (otel-span-correlated? sp)
    "True when SP carries a non-zero 128-bit W3C trace identifier."
    (or (> (.os-trace-id-hi sp) 0) (> (.os-trace-id-lo sp) 0)))

  (declare otel-span-start (eff:HasOtel :r => OtelSpanOptions -> (eff:Effect :r eff:RuntimeError OtelSpan)))
  (define (otel-span-start opts)
    (let ((name (.osp-name opts))
          (parent-tp (eff:opt-or "" (.osp-parent-traceparent opts)))
          (kind (.osp-kind opts))
          (level (.osp-log-level opts))
          (kind-code (otel-span-kind-code (.osp-kind opts)))
          (level-code (otel-log-level-code (.osp-log-level opts))))
      (do
        (eff:require-non-empty name (eff:RtInvalidArg "otel-span-start: span name must not be empty"))
        (eff:require (lisp (-> Boolean) (name)
                       (cl:eq (fk:route-tracing-metadata :native-events-as-logs cl:t name)
                              :trace-layer))
                     (eff:RtInvalidArg "otel-span-start: rejected by ACL2 route-tracing-metadata"))
        (rt-h <- (eff:eff-asks eff:otel-handle))
        (let rt = (eff:runtime-handle-raw rt-h))
        (let mk-span = (fn (h hi lo sid) (OtelSpan rt-h h name kind level hi lo sid)))
        (eff:from-ffi-rt eff:runtime-error-from-status rt "otel-span-start"
          (fn () (lisp (-> (Result I32 OtelSpan))
                       (rt name parent-tp kind-code level-code mk-span)
                   (cl:multiple-value-bind (st handle hi lo sid)
                       (ffi:otel-span-start rt name :traceparent parent-tp
                                                    :span-kind kind-code
                                                    :log-level level-code)
                     (cl:if (cl:zerop st)
                            (rt:make-result-ok (coalton:call-coalton-function mk-span handle hi lo sid))
                            (rt:make-result-err st)))))))))

  (declare otel-span-set-attrs (OtelSpan * (List OtelAttribute) -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-span-set-attrs sp attrs)
    (eff:eff-void
     (eff:eff-for-each attrs (fn (attr) (otel-span-set-attr sp (.oa-key attr) (.oa-value attr))))))

  (declare otel-span-context (OtelSpan -> (eff:Effect :r eff:RuntimeError TraceContext)))
  (define (otel-span-context sp)
    (eff:eff-map
     (fn (tp) (TraceContext (.os-trace-id-hi sp) (.os-trace-id-lo sp) (.os-span-id sp) tp))
     (otel-span-traceparent sp)))

  (declare current-span (Void -> (eff:Effect :r :e (Optional OtelSpan))))
  (define (current-span)
    "Return the innermost active `OtelSpan` on the current fiber, or `None`."
    (let ((mk-some (the (OtelSpan -> (Optional OtelSpan)) Some))
          (none-val (the (Optional OtelSpan) None)))
      (lisp (-> (eff:Effect :r :e (Optional OtelSpan))) (mk-some none-val)
        (rt:wrap-effect
         (rt:ast-with-fiber-ctx
          (cl:lambda (fiber)
            (cl:let ((sp (rt:fiber-current-span fiber)))
              (rt:wrap-effect
               (rt:ast-pure
                (cl:if sp
                       (coalton:call-coalton-function mk-some sp)
                       none-val))))))))))

  (declare %resolve-effective-parent-tp (OtelSpanOptions -> (eff:Effect :r :e (Optional String))))
  (define (%resolve-effective-parent-tp opts)
    (let ((explicit-tp (eff:opt-or "" (.osp-parent-traceparent opts)))
          (mk-some (the (String -> (Optional String)) Some))
          (none-val (the (Optional String) None)))
      (lisp (-> (eff:Effect :r :e (Optional String))) (explicit-tp mk-some none-val)
        (rt:wrap-effect
         (rt:ast-with-fiber-ctx
          (cl:lambda (fiber)
            (cl:let* ((stack (rt:fiber-active-fsc-stack fiber))
                      (resolved (fk:fsc-resolve-parent-traceparent explicit-tp stack)))
              (rt:wrap-effect
               (rt:ast-pure
                (cl:if (cl:and (cl:stringp resolved) (cl:plusp (cl:length resolved)))
                       (coalton:call-coalton-function mk-some resolved)
                       none-val))))))))))

  (declare otel-start-child-span
           (eff:HasOtel :r => OtelSpanOptions * U64 -> (eff:Effect :r eff:RuntimeError OtelSpan)))
  (define (otel-start-child-span opts parent-span-id)
    "Start a child `OtelSpan` explicitly linked to `parent-span-id`."
    (let ((name (.osp-name opts))
          (parent-tp (eff:opt-or "" (.osp-parent-traceparent opts)))
          (kind (.osp-kind opts))
          (level (.osp-log-level opts))
          (kind-code (otel-span-kind-code (.osp-kind opts)))
          (level-code (otel-log-level-code (.osp-log-level opts))))
      (do
        (eff:require-non-empty name (eff:RtInvalidArg "otel-start-child-span: span name must not be empty"))
        (eff:require (lisp (-> Boolean) (name)
                       (cl:eq (fk:route-tracing-metadata :native-events-as-logs cl:t name)
                              :trace-layer))
                     (eff:RtInvalidArg "otel-start-child-span: rejected by ACL2 route-tracing-metadata"))
        (rt-h <- (eff:eff-asks eff:otel-handle))
        (let rt = (eff:runtime-handle-raw rt-h))
        (let mk-span = (fn (h hi lo sid) (OtelSpan rt-h h name kind level hi lo sid)))
        (res <- (eff:eff-sync
                 (fn ()
                   (lisp (-> (Result eff:RuntimeError OtelSpan))
                         (rt name parent-tp parent-span-id kind-code level-code mk-span)
                     (cl:handler-case
                         (cl:multiple-value-bind (handle hi lo sid)
                             (ffi:otel-span-start-child rt name
                                                        :traceparent parent-tp
                                                        :parent-span-id parent-span-id
                                                        :span-kind kind-code
                                                        :log-level level-code)
                           (cl:when (cl:and (cl:plusp parent-span-id)
                                            (cl:or (cl:plusp hi) (cl:plusp lo))
                                            (cl:not (fk:obs-child-trace-pair-valid-p
                                                     hi lo parent-span-id hi lo sid)))
                             (cl:error "ACL2 Domain 25 child-span invariant violated (parent=~D sid=~D)"
                                       parent-span-id sid))
                           (rt:make-result-ok
                            (coalton:call-coalton-function mk-span handle hi lo sid)))
                       (cl:error (c)
                         (rt:make-result-err
                          (coalton:call-coalton-function
                           eff:RtInternalDefect (cl:princ-to-string c)))))))))
        (eff:eff-from-result res))))

  (declare otel-filter-allows? (eff:HasOtel :r => String * OtelLogLevel -> (eff:Effect :r :e Boolean)))
  (define (otel-filter-allows? target level)
    "Return True when Rust's live tracing filter admits `target` at `level`."
    (let ((lvl-code (otel-log-level-code level)))
      (do
        (rt <- (eff:asks-rt eff:otel-handle))
        (eff:eff-sync
         (fn ()
           (lisp (-> Boolean) (rt target lvl-code)
             (cl:not (cl:null (ffi:otel-filter-allows rt target lvl-code)))))))))

  (declare %active-parent-span-id (Void -> (eff:Effect :r :e U64)))
  (define (%active-parent-span-id)
    (lisp (-> (eff:Effect :r :e U64)) ()
      (rt:wrap-effect
       (rt:ast-with-fiber-ctx
        (cl:lambda (fiber)
          (cl:multiple-value-bind (_hi _lo sid _psid)
              (effect-internal::%fiber-active-trace-quad fiber)
            (cl:declare (cl:ignore _hi _lo _psid))
            (rt:wrap-effect (rt:ast-pure sid))))))))

  (declare %start-span-with-parent
           (eff:HasOtel :r => OtelSpanOptions -> (eff:Effect :r eff:RuntimeError (Tuple OtelSpan eff:RawVal))))
  (define (%start-span-with-parent opts)
    (do
      (parent-tp <- (%resolve-effective-parent-tp opts))
      (parent-sid <- (%active-parent-span-id))
      (let child-opts = (OtelSpanOptions (.osp-name opts) parent-tp (.osp-kind opts) (.osp-log-level opts)))
      (sp <- (if (and (eff:str-empty? (eff:opt-or "" (.osp-parent-traceparent opts)))
                      (> parent-sid 0))
                 (otel-start-child-span child-opts parent-sid)
                 (otel-span-start child-opts)))
      (tp <- (eff:eff-catch-all
              (otel-span-traceparent sp)
              (fn (_)
                (let ((hi (.os-trace-id-hi sp))
                      (lo (.os-trace-id-lo sp))
                      (sid (.os-span-id sp)))
                  (eff:eff-succeed
                   (lisp (-> String) (hi lo sid)
                     (cl:let ((formatted (fk:format-traceparent-bytes hi lo sid 0)))
                       (cl:if (cl:eq (cl:first formatted) :ok)
                              (cl:second formatted)
                              ""))))))))
      (let handle = (.os-handle sp))
      (let hi = (.os-trace-id-hi sp))
      (let lo = (.os-trace-id-lo sp))
      (let sid = (.os-span-id sp))
      (let entry = (lisp (-> eff:RawVal) (handle hi lo sid tp)
                     (fk:make-fsc-entry handle hi lo sid tp)))
      (eff:eff-succeed (Tuple sp entry))))

  (declare %push-span-ctx (OtelSpan * eff:RawVal * (eff:Effect :r :e :a) -> (eff:Effect :r :e :a)))
  (define (%push-span-ctx sp entry body)
    (lisp (-> (eff:Effect :r :e :a)) (sp entry body)
      (rt:wrap-effect (rt:ast-with-span-ctx sp entry body))))

  (declare %end-otel-span-for-exit-best-effort
           (OtelSpan * (eff:Exit :e :a) -> (eff:Effect :r :e-fin Unit)))
  (define (%end-otel-span-for-exit-best-effort sp ex)
    (let ((label (match ex
                   ((eff:Succeeded _)          "succeeded")
                   ((eff:Failed _)             "failed")
                   ((eff:Defected _)           "defected")
                   ((eff:Interrupted)          "interrupted")
                   ((eff:FinalizationFailed _) "finalization_failed")))
          (exit-kw (match ex
                     ((eff:Succeeded _)          (lisp (-> eff:RawVal) () :succeeded))
                     ((eff:Failed _)             (lisp (-> eff:RawVal) () :failed))
                     ((eff:Defected _)           (lisp (-> eff:RawVal) () :defected))
                     ((eff:Interrupted)          (lisp (-> eff:RawVal) () :interrupted))
                     ((eff:FinalizationFailed _) (lisp (-> eff:RawVal) () :finalization-failed))))
          (err-opt (match ex
                     ((eff:Defected msg)           (Some msg))
                     ((eff:FinalizationFailed msg) (Some msg))
                     (_                            None)))
          (status (if (lisp (-> Boolean) (exit-kw)
                        (cl:eq (fk:fsc-span-end-status exit-kw) :ok))
                      SpanStatusOk
                      SpanStatusError)))
      (do
        (eff:eff-ignore (otel-span-set-attr sp "effect.exit" label))
        (match err-opt
          ((Some msg) (eff:eff-ignore (otel-span-set-attr sp "error.message" msg)))
          ((None)     (eff:eff-unit)))
        (eff:eff-ignore (otel-span-end sp status)))))

  (declare %in-otel-span
           (eff:HasOtel :r => OtelSpanOptions * (List OtelAttribute) * (eff:Effect :r :e :a)
            -> (eff:Effect :r :e :a)))
  (define (%in-otel-span opts attrs body)
    (eff:eff-uninterruptible
     (eff:eff-fold-cause
      (%start-span-with-parent opts)
      (fn (start-exit)
        (match start-exit
          ((eff:Succeeded (Tuple sp entry))
           (do
             (match attrs
               ((Nil) (eff:eff-unit))
               (_     (eff:eff-ignore (otel-span-set-attrs sp attrs))))
             (eff:eff-on-exit
              (%push-span-ctx sp entry (eff:eff-interruptible body))
              (fn (ex) (%end-otel-span-for-exit-best-effort sp ex)))))
          ((eff:Failed _)
           (eff:eff-interruptible body))
          ((eff:Defected msg)
           (eff:eff-from-exit (eff:Defected msg)))
          ((eff:Interrupted)
           (eff:eff-from-exit eff:Interrupted))
          ((eff:FinalizationFailed msg)
           (eff:eff-from-exit (eff:FinalizationFailed msg))))))))

  (declare with-otel-span
           (eff:HasOtel :r => OtelSpanOptions * (OtelSpan -> (eff:Effect :r eff:RuntimeError :a))
            -> (eff:Effect :r eff:RuntimeError :a)))
  (define (with-otel-span opts use)
    (eff:eff-bracket
     (%start-span-with-parent opts)
     (fn (pair ex)
       (match pair
         ((Tuple sp _) (%end-otel-span-for-exit-best-effort sp ex))))
     (fn (pair)
       (match pair
         ((Tuple sp entry) (%push-span-ctx sp entry (use sp))))))))

(rt:defmacro! with-span (name cl:&body args)
  "Execute BODY inside an active fiber-local OTel span (error-polymorphic, best-effort when OTel is off):
     (otel:with-span \"orders.create\" :kind :server :attrs (:http.route \"/orders\")
       (otel:log! :info \"creating order\")
       (create-order req))"
  (%validate-span-name-literal name "with-span")
  (cl:let ((kind :internal)
           (level :info)
           (parent 'coalton-prelude:None)
           (attrs-spec cl:nil)
           (attrs-provided cl:nil)
           (rest args))
    (cl:loop :while (cl:and (cl:consp rest) (cl:keywordp (cl:car rest))) :do
      (cl:let ((kw (cl:car rest)))
        (cl:unless (cl:consp (cl:cdr rest))
          (cl:error "with-span: keyword option ~S is missing its value" kw))
        (cl:let ((val (cl:cadr rest)))
          (cl:case kw
            (:kind   (cl:setf kind val))
            (:level  (cl:setf level val))
            (:parent (cl:setf parent val))
            (:attrs  (cl:setf attrs-spec val
                              attrs-provided cl:t))
            (cl:otherwise
             (cl:error "with-span: unknown keyword option ~S (expected :kind :level :parent :attrs)" kw))))
        (cl:setf rest (cl:cddr rest))))
    (cl:when (cl:null rest)
      (cl:error "with-span: missing body form(s) for span ~S" name))
    (cl:let ((attrs-form
               (cl:cond
                 ((cl:or (cl:not attrs-provided) (cl:null attrs-spec)) 'coalton:Nil)
                 ((cl:and (cl:consp attrs-spec)
                          (cl:keywordp (cl:car attrs-spec)))
                  `(otel-attrs ,@attrs-spec))
                 (cl:t attrs-spec)))
             (body-form
               (cl:if (cl:null (cl:cdr rest))
                      (cl:car rest)
                      `(coalton:do ,@rest))))
      `(%in-otel-span (span-opts ,name :kind ,kind :level ,level :parent ,parent)
                      ,attrs-form
                      ,body-form))))

;; Correlated logs, OTel counter/histogram metrics, & async `EventRing` flush --

(eff:def-ffi-effect %emit-otel-log ((level OtelLogLevel) (target String) (message String) (hi U64) (lo U64) -> Unit)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-log" :status t
  :validate ((eff:require-non-empty target (eff:RtInvalidArg "otel-log: target must not be empty"))
             (%validate-log-dispatch level target))
  :let-binds ((lvl-code (otel-log-level-code level)))
  :lisp (ffi:otel-log-emit rt-raw lvl-code target message :trace-id-hi hi :trace-id-lo lo))

(eff:def-ffi-effect otel-read-recent-logs (-> :string)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-read-recent-logs"
  :lisp (ffi:otel-read-recent-logs rt-raw))

(eff:def-ffi-effect otel-recent-spans (-> :string)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-recent-spans"
  :lisp (ffi:otel-read-recent-spans rt-raw))

(eff:def-ffi-effect otel-log-structured
    ((level OtelLogLevel) (target String) (event-name String) (message String)
     (hi U64) (lo U64) (span-id U64) (parent-span-id U64) -> Unit)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-log-structured" :status t
  :validate ((eff:require-non-empty target (eff:RtInvalidArg "otel-log-structured: target must not be empty"))
             (eff:require-non-empty event-name (eff:RtInvalidArg "otel-log-structured: event-name must not be empty"))
             (eff:require (lisp (-> Boolean) (level)
                            (cl:let ((lvl-kw (cl:case (otel-log-level-code level)
                                               (0 :trace) (1 :debug) (2 :info) (3 :warn) (4 :error)
                                               (cl:otherwise cl:nil))))
                              (cl:and (fk:obs-level-p lvl-kw)
                                      (cl:equal (fk:obs-single-gate-emit cl:t lvl-kw cl:t) '(1 1)))))
                          (eff:RtInvalidArg "otel-log-structured: invalid severity rejected by Domain 25 kernel")))
  :let-binds ((lvl-code (otel-log-level-code level)))
  :lisp (ffi:otel-log-structured rt-raw lvl-code target event-name message
                                 :trace-id-hi hi :trace-id-lo lo
                                 :span-id span-id :parent-span-id parent-span-id))

(eff:def-ffi-effect %otel-configure-tracing-ffi ((filter-directives :string) (trace-event-ring? :bool) -> :unit)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-configure-tracing" :status cl:t
  :validate ((%validate-filter-directives filter-directives))
  :lisp (ffi:otel-configure-tracing rt-raw filter-directives :trace-event-ring trace-event-ring?))

(eff:def-ffi-effect %otel-configure-tracing-full-ffi ((opts OtelTracingOptions) -> :unit)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-configure-tracing-full" :status cl:t
  :validate ((%validate-filter-directives (.oto-filter-directives opts)))
  :let-binds ((filt (.oto-filter-directives opts))
              (ter? (.oto-trace-event-ring? opts))
              (con? (.oto-console-output? opts))
              (jsn? (.oto-json-format? opts)))
  :lisp (ffi:otel-configure-tracing rt-raw filt
                                    :trace-event-ring ter?
                                    :console-output con?
                                    :json-format jsn?))

(eff:def-ffi-effect %otel-configure-runtime-ffi ((cfg OtelRuntimeConfig) -> :unit)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-configure-runtime" :status cl:t
  :validate ((%validate-otel-runtime-config cfg))
  :let-binds ((svc  (.orc-service-name cfg))
              (filt (.orc-filter-directives cfg))
              (ep   (.orc-otlp-endpoint cfg))
              (lr   (otel-log-routing-code (.orc-log-routing cfg)))
              (ex   (otel-exporter-kind-code (.orc-exporter-kind cfg)))
              (sbm  (.orc-shutdown-budget-ms cfg))
              (bq   (.orc-batch-queue cfg))
              (bs   (.orc-batch-size cfg))
              (ter? (.orc-trace-event-ring? cfg))
              (con? (.orc-console-output? cfg))
              (jsn? (.orc-json-format? cfg))
              (fbs? (.orc-flush-before-shutdown? cfg)))
  :lisp (ffi:otel-configure-runtime rt-raw
                                    :service-name svc
                                    :filter-directives filt
                                    :otlp-endpoint ep
                                    :log-routing lr
                                    :exporter-kind ex
                                    :shutdown-budget-ms sbm
                                    :batch-queue bq
                                    :batch-size bs
                                    :trace-event-ring ter?
                                    :console-output con?
                                    :json-format jsn?
                                    :flush-before-shutdown fbs?))

(coalton-toplevel

  (declare otel-configure-tracing (eff:HasOtel :r => String * Boolean -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-configure-tracing filter-directives trace-event-ring?)
    (%otel-configure-tracing-ffi filter-directives trace-event-ring?))

  (declare otel-configure-tracing-full (eff:HasOtel :r => OtelTracingOptions -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-configure-tracing-full opts)
    (%otel-configure-tracing-full-ffi opts))

  (declare otel-configure-runtime (eff:HasOtel :r => OtelRuntimeConfig -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-configure-runtime cfg)
    (%otel-configure-runtime-ffi cfg)))

(eff:def-ffi-effect otel-inflight-ops (-> :string)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-inflight-ops"
  :lisp (ffi:runtime-inflight-ops rt-raw))

(eff:def-ffi-effect otel-export-snapshot (-> :string)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-export-snapshot"
  :lisp (ffi:otel-export-snapshot rt-raw))

(eff:def-ffi-effect otel-shutdown-providers (-> :unit)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-shutdown-providers" :status cl:t
  :validate ((eff:require (lisp (-> Boolean) ()
                            (fk:obs-shutdown-order-valid-p '(:logs :traces :metrics)))
                          (eff:RtInvalidConfig "otel-shutdown-providers: invalid shutdown order")))
  :lisp (ffi:otel-shutdown-providers rt-raw))

(coalton-toplevel

  (declare otel-inflight-ops-parsed (eff:HasOtel :r => Void -> (eff:Effect :r eff:RuntimeError (List InFlightOpRecord))))
  (define (otel-inflight-ops-parsed)
    "Read and parse active in-flight Rust `EventRing` operation TSV rows into typed `InFlightOpRecord`s."
    (let ((mk-rec (fn (oid sub lbl rid age tid sid) (InFlightOpRecord oid sub lbl rid age tid sid))))
      (eff:eff-map
       (fn (raw)
         (lisp (-> (List InFlightOpRecord)) (raw mk-rec)
           (%parse-inflight-tsv-rows raw mk-rec)))
       (otel-inflight-ops))))

  (declare otel-record-metric-labeled
           (eff:HasOtel :r => String * OtelMetricKind * OtelLatencyUnit * I64 * F64 * (List (Tuple String String))
            -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-record-metric-labeled name kind unit i64-val f64-val labels)
    "Record a labeled OTel metric sample (`MetricCounterU64`..`MetricLatencyMs`) through `OtelMetricRecorder`."
    (let ((kind-code (otel-metric-kind-code kind))
          (unit-code (otel-latency-unit-code unit))
          (unit-name (otel-latency-unit-name unit))
          (label-alist (eff:pairs->cl-alist labels)))
      (do
        (eff:require-non-empty name (eff:RtInvalidArg "otel-record-metric-labeled: metric name must not be empty"))
        (rt <- (eff:asks-rt eff:otel-handle))
        (eff:from-ffi-rt eff:runtime-error-from-status rt "otel-record-metric-labeled"
          (fn () (lisp (-> (Result I32 Unit))
                       (rt name kind-code unit-code unit-name i64-val f64-val label-alist)
                   (cl:block %record-metric
                     (cl:let* ((d25-safe (fk:obs-redact-fields label-alist))
                               (redacted (fk:redact-record-atomic
                                          d25-safe cl:nil ffi:+default-otel-record-bytes+))
                               (metric-kw (cl:cond
                                            ((cl:= kind-code ffi:+mandrill-otel-metric-counter-u64+)   :counter-u64)
                                            ((cl:= kind-code ffi:+mandrill-otel-metric-up-down-i64+)   :up-down-i64)
                                            ((cl:= kind-code ffi:+mandrill-otel-metric-gauge-i64+)     :gauge-i64)
                                            ((cl:= kind-code ffi:+mandrill-otel-metric-gauge-f64+)     :gauge-f64)
                                            ((cl:= kind-code ffi:+mandrill-otel-metric-histogram-f64+) :histogram-f64)
                                            ((cl:= kind-code ffi:+mandrill-otel-metric-latency-ms+)    :histogram-f64)
                                            (cl:t cl:nil))))
                       (cl:unless (cl:eq (cl:first redacted) :ok)
                         (cl:return-from %record-metric
                           (rt:make-result-err ffi:+mandrill-status-invalid-arg+)))
                       (cl:let ((admitted (fk:metric-admit-descriptor-series
                                           cl:nil name metric-kw unit-name
                                           (cl:second redacted) 1 ffi:+default-otel-metric-series+)))
                         (cl:unless (cl:eq (cl:first admitted) :ok)
                           (cl:return-from %record-metric
                             (rt:make-result-err ffi:+mandrill-status-invalid-arg+))))
                       (cl:when (cl:= kind-code ffi:+mandrill-otel-metric-latency-ms+)
                         (cl:when (cl:or (sb-ext:float-nan-p f64-val)
                                         (sb-ext:float-infinity-p f64-val)
                                         (cl:< f64-val 0.0d0)
                                         (cl:> f64-val 18446744073709.0d0))
                           (cl:return-from %record-metric
                             (rt:make-result-err ffi:+mandrill-status-invalid-arg+)))
                         (cl:let* ((nanos (cl:round (cl:* f64-val 1000000.0d0)))
                                   (u-kw (cl:intern (cl:string-upcase unit-name) "KEYWORD"))
                                   (exact (fk:metric-latency-exact nanos u-kw)))
                           (cl:unless (cl:eq (cl:first exact) :ok)
                             (cl:return-from %record-metric
                               (rt:make-result-err ffi:+mandrill-status-invalid-arg+)))))
                       (rt:ffi-status
                        (ffi:otel-record-metric-labeled
                         rt name kind-code
                         :latency-unit unit-code
                         :i64-val i64-val
                         :f64-val f64-val
                         :labels (cl:second redacted)))))))))))

  (declare %active-trace-ids (Void -> (eff:Effect :r :e (Tuple U64 U64))))
  (define (%active-trace-ids)
    (let ((mk-pair (the (U64 * U64 -> (Tuple U64 U64)) Tuple)))
      (lisp (-> (eff:Effect :r :e (Tuple U64 U64))) (mk-pair)
        (rt:wrap-effect
         (rt:ast-with-fiber-ctx
          (cl:lambda (fiber)
            (cl:let* ((stack (rt:fiber-active-fsc-stack fiber))
                      (ids (fk:fsc-active-trace-ids stack))
                      (hi (cl:first ids))
                      (lo (cl:second ids)))
              (rt:wrap-effect
               (rt:ast-pure
                (coalton:call-coalton-function mk-pair hi lo))))))))))

  (declare otel-log (eff:HasOtel :r => OtelLogLevel * String * String -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-log level target message)
    (do
      (ids <- (%active-trace-ids))
      (match ids
        ((Tuple hi lo) (%emit-otel-log level target message hi lo)))))

  (declare otel-log-in-span (eff:HasOtel :r => OtelSpan * OtelLogLevel * String * String -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-log-in-span sp level target message)
    (%emit-otel-log level target message (.os-trace-id-hi sp) (.os-trace-id-lo sp)))

  (declare otel-log-with-context (eff:HasOtel :r => TraceContext * OtelLogLevel * String * String -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-log-with-context ctx level target message)
    "Emit a trace-correlated diagnostic log bound to an explicit W3C `TraceContext`."
    (%emit-otel-log level target message (.w3c-trace-id-hi ctx) (.w3c-trace-id-lo ctx)))

  (declare %log-best-effort (eff:HasOtel :r => OtelLogLevel * String * String -> (eff:Effect :r :e Unit)))
  (define (%log-best-effort level target message)
    (eff:eff-ignore (otel-log level target message)))

  (declare %metric-count (eff:HasOtel :r => String * U64 -> (eff:Effect :r :e Unit)))
  (define (%metric-count name delta)
    (if (eff:str-empty? name)
        (eff:eff-unit)
        (eff:eff-ignore
         (do
           (rt <- (eff:asks-rt eff:otel-handle))
           (eff:from-ffi-rt eff:runtime-error-from-status rt "metric!"
             (fn () (lisp (-> (Result I32 Unit)) (rt name delta)
                      (rt:ffi-status (ffi:otel-record-counter rt name delta)))))))))

  (declare %metric-latency-ms (eff:HasOtel :r => String * F64 -> (eff:Effect :r :e Unit)))
  (define (%metric-latency-ms name duration-ms)
    (if (eff:str-empty? name)
        (eff:eff-unit)
        (eff:eff-ignore
         (do
           (rt <- (eff:asks-rt eff:otel-handle))
           (eff:from-ffi-rt eff:runtime-error-from-status rt "metric!"
             (fn () (lisp (-> (Result I32 Unit)) (rt name duration-ms)
                      (rt:ffi-status (ffi:otel-record-latency-ms rt name duration-ms))))))))))

(rt:defmacro! log! (level cl:&rest args)
  "Emit a best-effort, auto-correlated diagnostic log (error-polymorphic):
     (otel:log! :info \"hello requested for \" name)
     (otel:log! :warn :target \"sql.pool\" \"retrying tx \" attempt)"
  (cl:let* ((level-ctor (%resolve-strict-log-level level "log!"))
            (target-expr cl:nil)
            (msg-parts args))
    (cl:cond
      ((cl:and (cl:consp msg-parts) (cl:eq (cl:car msg-parts) :target))
       (cl:unless (cl:consp (cl:cdr msg-parts))
         (cl:error "log!: :target option is missing its value"))
       (cl:setf target-expr (cl:cadr msg-parts)
                msg-parts   (cl:cddr msg-parts))
       (cl:when (cl:stringp target-expr)
         (cl:unless (cl:and (cl:plusp (cl:length target-expr))
                            (cl:eq (fk:route-tracing-metadata :native-events-as-logs cl:nil target-expr)
                                   :log-bridge))
           (cl:error "log!: target ~S rejected by ACL2 route-tracing-metadata" target-expr))))
      ((cl:and (cl:consp msg-parts) (cl:keywordp (cl:car msg-parts)))
       (cl:error "log!: unknown keyword option ~S (expected :target)" (cl:car msg-parts)))
      (cl:t
       (cl:setf target-expr
                (cl:substitute #\_ #\- (cl:string-downcase (cl:package-name cl:*package*))))))
    (cl:when (cl:null msg-parts)
      (cl:error "log!: missing message form(s)"))
    (cl:let ((msg-expr (cl:if (cl:null (cl:cdr msg-parts))
                              (cl:car msg-parts)
                              `(eff:cat ,@msg-parts))))
      `(effect-otel::%log-best-effort ,level-ctor ,target-expr ,msg-expr))))

(rt:defmacro! metric! (kind name cl:&rest args)
  "Record a best-effort OTel metric sample (error-polymorphic):
     (otel:metric! :count :mer_hello_hellos_total)
     (otel:metric! :count :orders_placed 5)
     (otel:metric! :latency :http_request_ms elapsed-ms)
     (otel:metric! :up-down :active_conns -1)
     (otel:metric! :gauge :queue_depth 42)
     (otel:metric! :gauge-f64 :cpu_load 0.75d0)
     (otel:metric! :histogram :payload_bytes 128.0d0)
     (otel:metric! :count :orders_total 1 :labels (:route \"/orders\"))
     (otel:metric! :latency :op_ms 2.0d0 :unit :ms :labels (:op \"checkout\"))"
  (cl:let* ((kind-ctor (%resolve-metric-kind kind "metric!"))
            (name-expr
              (cl:cond
                ((cl:keywordp name)
                 (cl:let ((norm (cl:substitute #\_ #\- (cl:string-downcase (cl:symbol-name name)))))
                   (cl:unless (cl:plusp (cl:length norm))
                     (cl:error "metric!: metric name must not be empty"))
                   norm))
                ((cl:stringp name)
                 (cl:unless (cl:plusp (cl:length name))
                   (cl:error "metric!: metric name must not be empty"))
                 name)
                (cl:t name)))
            (val-expr cl:nil)
            (rest args)
            (labels-spec cl:nil)
            (labels-provided cl:nil)
            (unit-kw :ms))
    (cl:cond
      ((cl:and (cl:consp rest) (cl:not (cl:keywordp (cl:car rest))))
       (cl:setf val-expr (cl:car rest)
                rest     (cl:cdr rest)))
      ((cl:eq kind :count)
       (cl:setf val-expr 1))
      (cl:t
       (cl:error "metric!: missing value for ~S metric ~S" kind name)))
    (cl:loop :while (cl:consp rest) :do
      (cl:let ((kw (cl:car rest)))
        (cl:unless (cl:keywordp kw)
          (cl:error "metric!: unexpected trailing form ~S (expected :labels or :unit)" kw))
        (cl:unless (cl:consp (cl:cdr rest))
          (cl:error "metric!: keyword option ~S is missing its value" kw))
        (cl:let ((v (cl:cadr rest)))
          (cl:case kw
            (:labels (cl:setf labels-spec v
                              labels-provided cl:t))
            (:unit   (cl:setf unit-kw v))
            (cl:otherwise
             (cl:error "metric!: unknown keyword option ~S (expected :labels :unit)" kw))))
        (cl:setf rest (cl:cddr rest))))
    (cl:let* ((unit-ctor (%resolve-latency-unit unit-kw "metric!"))
              (has-labels? cl:nil)
              (labels-expr
                (cl:cond
                  ((cl:or (cl:not labels-provided) (cl:null labels-spec))
                   'coalton:Nil)
                  ((cl:and (cl:consp labels-spec) (cl:keywordp (cl:car labels-spec)))
                   (cl:unless (cl:evenp (cl:length labels-spec))
                     (cl:error "metric!: :labels plist must have an even number of key/value pairs, got ~S"
                               labels-spec))
                   (cl:setf has-labels? cl:t)
                   `(coalton:make-list
                     ,@(cl:loop :for (k v) :on labels-spec :by #'cl:cddr
                                :collect `(coalton-prelude:Tuple
                                           ,(cl:if (cl:keywordp k)
                                                   (cl:substitute #\_ #\- (cl:string-downcase (cl:symbol-name k)))
                                                   k)
                                           ,v))))
                  (cl:t
                   (cl:setf has-labels? cl:t)
                   labels-spec))))
      (cl:cond
        ((cl:and (cl:eq kind :count) (cl:not has-labels?))
         `(effect-otel::%metric-count ,name-expr ,val-expr))
        ((cl:and (cl:eq kind :latency) (cl:not has-labels?) (cl:eq unit-kw :ms))
         `(effect-otel::%metric-latency-ms ,name-expr ,val-expr))
        (cl:t
         (cl:let ((i64-val (cl:if (cl:member kind '(:count :up-down :gauge)) val-expr 0))
                  (f64-val (cl:if (cl:member kind '(:gauge-f64 :histogram :latency)) val-expr 0.0d0)))
           `(eff:eff-ignore
             (otel-record-metric-labeled ,name-expr ,kind-ctor ,unit-ctor
                                         ,i64-val ,f64-val ,labels-expr))))))))

(eff:def-record OtelFlushSummary (:eq cl:t)
  (:ofs-spans-ended  :u64 :accessor otel-flush-spans-ended)
  (:ofs-logs-emitted :u64 :accessor otel-flush-logs-emitted))

(coalton-toplevel

  (declare otel-flush (eff:HasOtel :r => Void -> (eff:Effect :r eff:RuntimeError OtelFlushSummary)))
  (define (otel-flush)
    (do
      (ev <- (eff:await-runtime-op
              (fn (env op-id)
                (let ((rt (eff:runtime-handle-raw (eff:otel-handle env))))
                  (lisp (-> I32) (rt op-id) (ffi:otel-submit-flush rt op-id))))))
      (let st = (eff:async-event-status ev))
      (if (== st 0)
          (eff:eff-succeed (OtelFlushSummary (eff:async-event-resource-id ev)
                                             (eff:async-event-aux-id ev)))
          (eff:eff-fail (eff:runtime-error-from-status st "otel-submit-flush"))))))

;; Universal OTLP HTTP transport handler (works directly on `cl/effect`, zero MER dependency)

(eff:def-enum OtlpSignal (:prefix otlp-signal :code-type :u64 :sql cl:nil :html cl:nil)
  (OtlpTraces  :code 0)
  (OtlpLogs    :code 1)
  (OtlpMetrics :code 2))

(eff:def-record OtlpExportBatch (:eq cl:t)
  (:oeb-signal  OtlpSignal           :accessor otlp-batch-signal)
  (:oeb-method  :string              :accessor otlp-batch-method)
  (:oeb-url     :string              :accessor otlp-batch-url)
  (:oeb-headers (:list eff:HttpHeader) :accessor otlp-batch-headers)
  (:oeb-body    eff:Octets           :accessor otlp-batch-body))

(eff:def-record OtlpExportResponse (:eq cl:t :make make-otlp-export-response)
  (:oer-status  :u16                 :accessor otlp-response-status)
  (:oer-headers (:list eff:HttpHeader) :accessor otlp-response-headers)
  (:oer-body    eff:Octets           :accessor otlp-response-body))

(cl:defun effect-otel-internal:make-cl-otlp-event-handler (rt-raw handler-fn)
  "Build a scheduler event callback for `+mandrill-event-otel-export-request+` (`25`).
HANDLER-FN receives `(signal-kw method url headers-alist body-octets)` and returns
`(values status-code resp-headers-alist resp-body-octets)`. Guarantees settlement even on error."
  (cl:lambda (ev)
    (cl:let ((op-id (ffi:runtime-event-op-id ev))
             (sig-code (ffi:runtime-event-resource-id ev)))
      (cl:handler-case
          (cl:multiple-value-bind (ist packed)
              (ffi:effect-http-transport-pending-inspect rt-raw op-id)
            (cl:if (cl:zerop ist)
                   (cl:multiple-value-bind (method url hdrs body _sid)
                       (ffi:unpack-pending-http-request packed)
                     (cl:declare (cl:ignore _sid))
                     (cl:let ((sig-kw (cl:case sig-code (0 :traces) (1 :logs) (2 :metrics) (cl:otherwise :traces))))
                       (cl:multiple-value-bind (status resp-hdrs resp-body)
                           (cl:funcall handler-fn sig-kw method url hdrs body)
                         (ffi:effect-http-transport-settle-pending
                          rt-raw op-id (cl:or status 200)
                          :headers resp-hdrs
                          :body (cl:or resp-body (rt:make-empty-octets))))))
                   (ffi:effect-http-transport-settle-pending
                    rt-raw op-id 500 :headers cl:nil :body (rt:make-empty-octets))))
        (cl:error (c)
          (ffi:otel-log-structured
           rt-raw
           ffi:+mandrill-otel-log-error+
           "effect_otel::otlp"
           "otel.export.handler_failed"
           (cl:format cl:nil "op_id=~D signal=~D err=~A" op-id sig-code c))
          (cl:handler-case
              (ffi:effect-http-transport-settle-pending
               rt-raw op-id 500 :headers cl:nil :body (rt:make-empty-octets))
            (cl:error (settle-err)
              (ffi:otel-log-structured
               rt-raw
               ffi:+mandrill-otel-log-error+
               "effect_otel::otlp"
               "otel.export.settle_failed"
               (cl:format cl:nil "op_id=~D signal=~D settle_err=~A"
                          op-id sig-code settle-err)))))))))

(cl:defun %coalton-headers-from-alist (alist mk-hdr)
  (cl:let ((acc (coalton:coalton coalton:Nil)))
    (cl:dolist (pair (cl:reverse alist) acc)
      (cl:setf acc (coalton:call-coalton-function
                    coalton:Cons
                    (coalton:call-coalton-function mk-hdr (cl:car pair) (cl:cdr pair))
                    acc)))))

(cl:defun %coalton-headers-to-alist (hdrs get-name get-val)
  (cl:let ((out cl:nil)
           (cur hdrs))
    (cl:loop :while (coalton:coalton
                     (coalton:match (coalton:lisp (coalton:-> (coalton:List eff:HttpHeader)) () cur)
                       ((coalton:Nil) coalton:False)
                       ((coalton:Cons coalton:_ coalton:_) coalton:True)))
             :do (cl:let ((h (coalton:coalton
                              (coalton:match (coalton:lisp (coalton:-> (coalton:List eff:HttpHeader)) () cur)
                                ((coalton:Cons x coalton:_) x)
                                ((coalton:Nil) (coalton:lisp (coalton:-> eff:HttpHeader) () cl:nil))))))
                   (cl:push (cl:cons (coalton:call-coalton-function get-name h)
                                     (coalton:call-coalton-function get-val h))
                            out)
                   (cl:setf cur (coalton:coalton
                                 (coalton:match (coalton:lisp (coalton:-> (coalton:List eff:HttpHeader)) () cur)
                                   ((coalton:Cons coalton:_ xs) xs)
                                   ((coalton:Nil) coalton:Nil))))))
    (cl:nreverse out)))

(cl:defun %make-coalton-otlp-event-handler (rt-raw handler-fn mk-batch mk-hdr
                                            get-status get-hdrs get-body get-hname get-hval)
  (effect-otel-internal:make-cl-otlp-event-handler
   rt-raw
   (cl:lambda (sig-kw method url hdrs-alist body-octets)
     (cl:let* ((sig-val (cl:case sig-kw
                          (:traces  (coalton:coalton OtlpTraces))
                          (:logs    (coalton:coalton OtlpLogs))
                          (:metrics (coalton:coalton OtlpMetrics))
                          (cl:otherwise (coalton:coalton OtlpTraces))))
               (c-hdrs (%coalton-headers-from-alist hdrs-alist mk-hdr))
               (batch (coalton:call-coalton-function mk-batch sig-val method url c-hdrs body-octets))
               (resp (coalton:call-coalton-function handler-fn batch)))
       (cl:values
        (coalton:call-coalton-function get-status resp)
        (%coalton-headers-to-alist (coalton:call-coalton-function get-hdrs resp) get-hname get-hval)
        (coalton:call-coalton-function get-body resp))))))

(coalton-toplevel

  (declare otlp-ok-response (Void -> OtlpExportResponse))
  (define (otlp-ok-response)
    "Standard HTTP 200 `{}` OTLP/HTTP collector acknowledgement."
    (OtlpExportResponse 200
                        (singleton (eff:make-http-header "content-type" "application/json"))
                        (eff:octets-from-string "{}")))

  (declare otel-register-otlp-handler
           (eff:FiberScheduler * (OtlpExportBatch -> OtlpExportResponse) -> Unit))
  (define (otel-register-otlp-handler sched handler-fn)
    "Register a typed Coalton OTLP/HTTP export handler directly on any `FiberScheduler`
     (universal across `cl/effect` + `cl/effect_otel`, zero MER or `effect-ring` dependency)."
    (let ((rt-raw (eff:runtime-handle-raw (eff:scheduler-runtime-handle sched)))
          (mk-batch OtlpExportBatch)
          (mk-hdr eff:make-http-header)
          (get-st otlp-response-status)
          (get-hdrs otlp-response-headers)
          (get-body otlp-response-body)
          (get-hn eff:http-header-name)
          (get-hv eff:http-header-value))
      (eff:scheduler-register-otlp-handler
       sched
       (fn (raw-ev)
         (progn
           (lisp (-> eff:RawVal)
                 (rt-raw raw-ev handler-fn mk-batch mk-hdr get-st get-hdrs get-body get-hn get-hv)
             (cl:let ((cb (%make-coalton-otlp-event-handler
                           rt-raw handler-fn mk-batch mk-hdr get-st get-hdrs get-body get-hn get-hv)))
               (cl:funcall cb raw-ev)))
           Unit)))))

  (declare otel-register-fiber-otlp-handler
           (eff:HasOtel :r => (OtlpExportBatch -> OtlpExportResponse) -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-register-fiber-otlp-handler handler-fn)
    "Register a typed Coalton OTLP/HTTP export handler on the current fiber's active `FiberScheduler`
     (works directly inside `eff:run-budget` with zero MER or `effect-ring` dependency)."
    (let ((mk-batch OtlpExportBatch)
          (mk-hdr eff:make-http-header)
          (get-st otlp-response-status)
          (get-hdrs otlp-response-headers)
          (get-body otlp-response-body)
          (get-hn eff:http-header-name)
          (get-hv eff:http-header-value))
      (do
        (rt-raw <- (eff:asks-rt eff:otel-handle))
        (ok? <- (lisp (-> (eff:Effect :r eff:RuntimeError Boolean))
                      (rt-raw handler-fn mk-batch mk-hdr get-st get-hdrs get-body get-hn get-hv)
                  (rt:wrap-effect
                   (rt:ast-with-fiber-ctx
                    (cl:lambda (fiber)
                      (cl:let ((sched (rt:fiber-scheduler fiber)))
                        (cl:if sched
                               (cl:progn
                                 (rt:scheduler-register-otlp-handler
                                  sched
                                  (%make-coalton-otlp-event-handler
                                   rt-raw handler-fn mk-batch mk-hdr
                                   get-st get-hdrs get-body get-hn get-hv))
                                 (rt:wrap-effect (rt:ast-pure coalton:True)))
                               (rt:wrap-effect (rt:ast-pure coalton:False)))))))))
        (eff:require ok? (eff:RtInvalidConfig "otel-register-fiber-otlp-handler requires an active FiberScheduler"))))))
