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
      (cl:t                parent))))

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

(cl:defmacro otel-config (cl:&key (service-name "mandrill")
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
  "Data-driven Clojure/Malli builder for `OtelRuntimeConfig`, eagerly validated via ACL2
   Domain 14 `mandrill-formal-kernels:validate-telemetry-config`."
  `(%make-otel-runtime-config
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

(cl:defmacro otel-tracing-options (filter-directives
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

(cl:defun %parse-inflight-tsv-rows (raw mk-rec)
  "Decode TSV rows `(op-id subsystem label resource-id age-ms [trace-id span-id])` into Coalton `(List InFlightOpRecord)`."
  (cl:let ((acc (coalton:coalton coalton:Nil))
           (rows cl:nil)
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
                (cl:push (coalton:call-coalton-function
                          mk-rec
                          (parse-u64 (cl:nth 0 cols))
                          (cl:or (cl:nth 1 cols) "")
                          (cl:or (cl:nth 2 cols) "")
                          (parse-u64 (cl:nth 3 cols))
                          (parse-u64 (cl:nth 4 cols))
                          (cl:or (cl:nth 5 cols) "")
                          (cl:or (cl:nth 6 cols) ""))
                         rows))))))
      (cl:dolist (rec rows acc)
        (cl:setf acc (coalton:call-coalton-function coalton:Cons rec acc))))))

(coalton-toplevel

  (declare %make-otel-runtime-config
           (String * String * String * OtelLogRouting * OtelExporterKind * U64 * U32 * U32
            * Boolean * Boolean * Boolean * Boolean
            -> (Result eff:RuntimeError OtelRuntimeConfig)))
  (define (%make-otel-runtime-config service-name filter-directives otlp-endpoint
                                     log-routing exporter-kind shutdown-budget-ms
                                     batch-queue batch-size trace-event-ring?
                                     console-output? json-format? flush-before-shutdown?)
    (let ((lr-name (otel-log-routing-name log-routing))
          (ex-name (otel-exporter-kind-name exporter-kind))
          (cfg (OtelRuntimeConfig service-name filter-directives otlp-endpoint
                                  log-routing exporter-kind shutdown-budget-ms
                                  batch-queue batch-size trace-event-ring?
                                  console-output? json-format? flush-before-shutdown?))
          (mk-ok  (the (OtelRuntimeConfig -> (Result eff:RuntimeError OtelRuntimeConfig)) Ok))
          (mk-err (the (String -> (Result eff:RuntimeError OtelRuntimeConfig))
                       (fn (m) (Err (eff:RtInvalidConfig m))))))
      (lisp (-> (Result eff:RuntimeError OtelRuntimeConfig))
            (service-name filter-directives otlp-endpoint lr-name ex-name shutdown-budget-ms
             batch-queue batch-size cfg mk-ok mk-err)
        (cl:let* ((lr-kw (cl:intern (cl:string-upcase lr-name) "KEYWORD"))
                  (ex-kw (cl:intern (cl:string-upcase ex-name) "KEYWORD"))
                  (trimmed-ep (cl:string-trim '(#\Space #\Tab #\Return #\Newline) otlp-endpoint))
                  (ep-ok (cl:or (cl:not (cl:eq ex-kw :otlp))
                                (cl:and (cl:>= (cl:length trimmed-ep) 7)
                                        (cl:string= trimmed-ep "http://" :end1 7))
                                (cl:and (cl:>= (cl:length trimmed-ep) 8)
                                        (cl:string= trimmed-ep "https://" :end1 8))))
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
            ((cl:not ep-ok)
             (coalton:call-coalton-function
              mk-err
              "OTLP exporter requires an http:// or https:// :otlp-endpoint"))
            ((cl:eq (cl:first check) :ok)
             (coalton:call-coalton-function mk-ok cfg))
            (cl:t
             (coalton:call-coalton-function
              mk-err
              (cl:format cl:nil "Invalid OTel runtime config (~S)" (cl:second check)))))))))

  (declare %validate-filter-directives (String -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (%validate-filter-directives raw)
    (let ((mk-ok  (the (Unit -> (Result eff:RuntimeError Unit)) Ok))
          (mk-err (the (String -> (Result eff:RuntimeError Unit))
                       (fn (m) (Err (eff:RtInvalidArg m))))))
      (eff:eff-from-result
       (lisp (-> (Result eff:RuntimeError Unit)) (raw mk-ok mk-err)
         (cl:let ((parsed (fk:parse-tracing-directives raw)))
           (cl:if (cl:eq (cl:first parsed) :ok)
                  (coalton:call-coalton-function mk-ok coalton:Unit)
                  (coalton:call-coalton-function
                   mk-err
                   (cl:format cl:nil "Invalid tracing filter directives ~S (~S)"
                              raw (cl:second parsed))))))))))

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

  (declare trace-context-header (TraceContext -> (Tuple String String)))
  (define (trace-context-header ctx) (Tuple (traceparent-header-name) (.w3c-traceparent ctx)))

  (declare trace-context-http-header (TraceContext -> eff:HttpHeader))
  (define (trace-context-http-header ctx)
    (eff:make-http-header (traceparent-header-name) (.w3c-traceparent ctx)))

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

(cl:defmacro otel-attrs (cl:&rest kv-pairs)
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

(cl:defmacro span-opts (name cl:&key (kind :internal) (parent 'coalton-prelude:None) (level :info))
  "Data-driven Clojure/Malli builder for `OtelSpanOptions`:
     (otel:span-opts \"cafe.http\" :kind :server :parent inbound-tp :level :info)"
  `(%make-otel-span-options ,name
                            ,(%resolve-parent-traceparent-form parent)
                            ,(%resolve-span-kind-form kind "span-opts")
                            ,(%resolve-log-level-form level "span-opts")))

(coalton-toplevel

  (declare %make-otel-span-options (String * (Optional String) * OtelSpanKind * OtelLogLevel -> (Result eff:RuntimeError OtelSpanOptions)))
  (define (%make-otel-span-options name parent-traceparent kind log-level)
    (if (eff:str-empty? name)
        (Err (eff:RtInvalidArg "span-opts: span name must not be empty"))
        (Ok (OtelSpanOptions name parent-traceparent kind log-level)))))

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

  (define (%end-otel-span-for-exit sp ex)
    (let ((label (match ex
                   ((eff:Succeeded _)          "succeeded")
                   ((eff:Failed _)             "failed")
                   ((eff:Defected _)           "defected")
                   ((eff:Interrupted)          "interrupted")
                   ((eff:FinalizationFailed _) "finalization_failed")))
          (err-opt (match ex
                     ((eff:Defected msg)           (Some msg))
                     ((eff:FinalizationFailed msg) (Some msg))
                     (_                            None)))
          (status (if (eff:exit-succeeded? ex) SpanStatusOk SpanStatusError)))
      (do
        (eff:eff-ignore (otel-span-set-attr sp "effect.exit" label))
        (match err-opt
          ((Some msg) (eff:eff-ignore (otel-span-set-attr sp "error.message" msg)))
          ((None)     (eff:eff-unit)))
        (otel-span-end sp status))))

  (declare with-otel-span (eff:HasOtel :r => OtelSpanOptions * (OtelSpan -> (eff:Effect :r eff:RuntimeError :a)) -> (eff:Effect :r eff:RuntimeError :a)))
  (define (with-otel-span opts use)
    (eff:eff-bracket (otel-span-start opts) %end-otel-span-for-exit use))

  (declare with-otel-span-in (eff:HasOtel :r => OtelSpanOptions * (eff:RuntimeError -> :e) * (OtelSpan -> (eff:Effect :r :e :a)) -> (eff:Effect :r :e :a)))
  (define (with-otel-span-in opts map-err use)
    (eff:eff-bracket (eff:eff-map-error map-err (otel-span-start opts))
                     %end-otel-span-for-exit
                     use))

  (declare with-child-otel-span (eff:HasOtel :r => OtelSpan * String * OtelSpanKind * (OtelSpan -> (eff:Effect :r eff:RuntimeError :a)) -> (eff:Effect :r eff:RuntimeError :a)))
  (define (with-child-otel-span parent name kind use)
    (do
      (parent-tp <- (otel-span-traceparent parent))
      (opts      <- (eff:eff-from-result (%make-otel-span-options name (Some parent-tp) kind OtelLogInfo)))
      (with-otel-span opts use)))

  (declare with-server-otel-span (eff:HasOtel :r => String * (Optional String) * (OtelSpan -> (eff:Effect :r eff:RuntimeError :a)) -> (eff:Effect :r eff:RuntimeError :a)))
  (define (with-server-otel-span name inbound-traceparent use)
    (do
      (opts <- (eff:eff-from-result (%make-otel-span-options name inbound-traceparent SpanServer OtelLogInfo)))
      (with-otel-span opts use)))

  (declare with-client-otel-span (eff:HasOtel :r => OtelSpan * String * (OtelSpan -> (eff:Effect :r eff:RuntimeError :a)) -> (eff:Effect :r eff:RuntimeError :a)))
  (define (with-client-otel-span parent name use)
    (with-child-otel-span parent name SpanClient use)))

;; Correlated logs, OTel counter/histogram metrics, & async `EventRing` flush --

(eff:def-ffi-effect %emit-otel-log ((level OtelLogLevel) (target String) (message String) (hi U64) (lo U64) -> Unit)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-log" :status t
  :validate ((eff:require-non-empty target (eff:RtInvalidArg "otel-log: target must not be empty")))
  :let-binds ((lvl-code (otel-log-level-code level)))
  :lisp (ffi:otel-log-emit rt-raw lvl-code target message :trace-id-hi hi :trace-id-lo lo))

(eff:def-ffi-effect otel-read-recent-logs (-> :string)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-read-recent-logs"
  :lisp (ffi:otel-read-recent-logs rt-raw))

(eff:def-ffi-effect otel-configure-tracing ((filter-directives :string) (trace-event-ring? :bool) -> :unit)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-configure-tracing" :status cl:t
  :validate ((%validate-filter-directives filter-directives))
  :lisp (ffi:otel-configure-tracing rt-raw filter-directives :trace-event-ring trace-event-ring?))

(eff:def-ffi-effect otel-configure-tracing-full ((opts OtelTracingOptions) -> :unit)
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

(eff:def-ffi-effect otel-configure-runtime ((cfg OtelRuntimeConfig) -> :unit)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-configure-runtime" :status cl:t
  :validate ((%validate-filter-directives (.orc-filter-directives cfg)))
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
                       :labels label-alist)))))))))

  (declare otel-log (eff:HasOtel :r => OtelLogLevel * String * String -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-log level target message) (%emit-otel-log level target message 0 0))

  (declare otel-log-in-span (eff:HasOtel :r => OtelSpan * OtelLogLevel * String * String -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-log-in-span sp level target message)
    (%emit-otel-log level target message (.os-trace-id-hi sp) (.os-trace-id-lo sp)))

  (declare otel-log-with-context (eff:HasOtel :r => TraceContext * OtelLogLevel * String * String -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (otel-log-with-context ctx level target message)
    "Emit a trace-correlated diagnostic log bound to an explicit W3C `TraceContext`."
    (%emit-otel-log level target message (.w3c-trace-id-hi ctx) (.w3c-trace-id-lo ctx)))

  (declare otel-record-counter (eff:HasOtel :r => String * String * U64 -> (eff:Effect :r eff:RuntimeError Boolean)))
  (define (otel-record-counter name _help delta)
    "Increment a named monotonic OTel counter by DELTA (`True` when recorded, `False` when OTel is disabled)."
    (do
      (eff:require-non-empty name (eff:RtInvalidArg "otel-record-counter: metric name must not be empty"))
      (rt <- (eff:asks-rt eff:otel-handle))
      (eff:eff-catch-all
       (eff:eff-map
        (fn (_) True)
        (eff:from-ffi-rt eff:runtime-error-from-status rt "otel-record-counter"
          (fn () (lisp (-> (Result I32 Unit)) (rt name delta)
                   (rt:ffi-status (ffi:otel-record-counter rt name delta))))))
       (fn (err)
         (match err
           ((eff:RtSubsystemDisabled _) (eff:eff-succeed False))
           (_                           (eff:eff-fail err)))))))

  (declare otel-record-latency-ms (eff:HasOtel :r => String * F64 -> (eff:Effect :r eff:RuntimeError Boolean)))
  (define (otel-record-latency-ms name duration-ms)
    "Observe a latency sample in milliseconds on a named OTel explicit-bucket histogram (`True` when recorded, `False` when OTel is disabled)."
    (do
      (eff:require-non-empty name (eff:RtInvalidArg "otel-record-latency-ms: metric name must not be empty"))
      (rt <- (eff:asks-rt eff:otel-handle))
      (eff:eff-catch-all
       (eff:eff-map
        (fn (_) True)
        (eff:from-ffi-rt eff:runtime-error-from-status rt "otel-record-latency-ms"
          (fn () (lisp (-> (Result I32 Unit)) (rt name duration-ms)
                   (rt:ffi-status (ffi:otel-record-latency-ms rt name duration-ms))))))
       (fn (err)
         (match err
           ((eff:RtSubsystemDisabled _) (eff:eff-succeed False))
           (_                           (eff:eff-fail err))))))))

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
