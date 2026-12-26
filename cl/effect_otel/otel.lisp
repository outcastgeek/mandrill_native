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

  (cl:defun %resolve-parent-traceparent-form (parent)
    (cl:cond
      ((cl:null parent)    'coalton-prelude:None)
      ((cl:stringp parent) `(coalton-prelude:Some ,parent))
      (cl:t                parent))))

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
    "Validate W3C Trace Context Level 1 `traceparent` header in Rust `mandrill_otel_validate_traceparent`."
    (let ((mk-ok  (the (String -> (Result eff:RuntimeError String)) Ok))
          (mk-err (the (String -> (Result eff:RuntimeError String)) (fn (m) (Err (eff:RtInvalidArg m))))))
      (lisp (-> (Result eff:RuntimeError String)) (raw mk-ok mk-err)
        (cl:multiple-value-bind (st canonical) (ffi:otel-validate-traceparent raw)
          (cl:if (cl:zerop st)
                 (coalton:call-coalton-function mk-ok canonical)
                 (coalton:call-coalton-function mk-err "Invalid W3C traceparent header")))))))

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
  :lisp (ffi:otel-configure-tracing rt-raw filter-directives :trace-event-ring trace-event-ring?))

(eff:def-ffi-effect otel-inflight-ops (-> :string)
  :cap eff:HasOtel :handle eff:otel-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "otel-inflight-ops"
  :lisp (ffi:runtime-inflight-ops rt-raw))

(coalton-toplevel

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
