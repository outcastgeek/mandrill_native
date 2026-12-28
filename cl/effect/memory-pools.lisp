;;;; cl/effect/memory-pools.lisp
;;;;
;;;; Phase R9 Coalton 0.2 APIs over `libmandrill_runtime`:
;;;; - ACL2 Domain 16 validated `RuntimePolicyConfig` & policy-aware runtime creation
;;;; - Cooperative bidirectional Rust operation cancellation (`op-cancel`)
;;;; - Per-region, full-report, `RunFrames`, & `ProgramAllocator` telemetry
;;;; - Bounded `Diagnostics` (`record`/`drain`/`discarded`) & `PreparedConsole`
;;;; - Managed regional `MemoryScope` (`BoundedAllocation` / `PreparedReuse`),
;;;;   `RegionalBuffer` / `SharedRegionalBuffer` / `RegionalText`,
;;;;   `RegionalSlotPool`, `RegionalFramePool`, & `NativeAllocDomain`.

(in-package #:effect)

;; Phase R9 Policy, Region, & Console Enums -----------------------------------

(def-enum MemoryRegion (:prefix memory-region :code-type :u32
                        :json cl:nil :sql cl:nil :html cl:nil)
  (RegionEventRing :code ffi:+mandrill-region-event-ring+)
  (RegionTokio     :code ffi:+mandrill-region-tokio+)
  (RegionRayon     :code ffi:+mandrill-region-rayon+)
  (RegionServer    :code ffi:+mandrill-region-server+)
  (RegionHtml      :code ffi:+mandrill-region-html+)
  (RegionCms       :code ffi:+mandrill-region-cms+)
  (RegionSql       :code ffi:+mandrill-region-sql+)
  (RegionIdentity  :code ffi:+mandrill-region-identity+)
  (RegionWeb       :code ffi:+mandrill-region-web+)
  (RegionOtel      :code ffi:+mandrill-region-otel+)
  (RegionTracing   :code ffi:+mandrill-region-tracing+)
  (RegionProcess   :code ffi:+mandrill-region-process+))

(def-enum MemoryPolicyKind (:prefix memory-policy-kind :code-type :u32
                            :json cl:nil :sql cl:nil :html cl:nil)
  (PolicyBoundedAllocation :code ffi:+mandrill-memory-policy-bounded-allocation+)
  (PolicyPreparedReuse     :code ffi:+mandrill-memory-policy-prepared-reuse+))

(def-enum PanicOverflowKind (:prefix panic-overflow-kind :code-type :u32
                             :json cl:nil :sql cl:nil :html cl:nil)
  (PanicOverflowUtf8Prefix :code ffi:+mandrill-panic-overflow-utf8-prefix+)
  (PanicOverflowSummary    :code ffi:+mandrill-panic-overflow-summary+))

(def-enum DiagnosticOverflowKind (:prefix diagnostic-overflow-kind :code-type :u32
                                  :json cl:nil :sql cl:nil :html cl:nil)
  (DiagOverflowDiscardOldest :code ffi:+mandrill-diag-overflow-discard-oldest+)
  (DiagOverflowDiscardNewest :code ffi:+mandrill-diag-overflow-discard-newest+))

(def-enum ConsoleChannel (:prefix console-channel :code-type :u32
                          :json cl:nil :sql cl:nil :html cl:nil)
  (ConsoleStdout :code ffi:+mandrill-console-stdout+)
  (ConsoleStderr :code ffi:+mandrill-console-stderr+))

;; Runtime Policy Configuration (Validated Eagerly via ACL2 Domain 16) --------

(def-record RuntimePolicyConfig (:eq cl:t :prefix runtime-policy)
  (:memory-policy                     MemoryPolicyKind)
  (:custom-alignment                  :u64)
  (:provider-drain-observers          :u32)
  (:event-ring-cleanup-entries        :u32)
  (:run-frames-cancellation-listeners :u32)
  (:run-frames-child-groups           :u32)
  (:panic-message-overflow            PanicOverflowKind)
  (:inflight-capacity                 :u32)
  (:teardown-task-abort-ms            :u32)
  (:teardown-drain-timeout-ms         :u32)
  (:diagnostic-overflow               DiagnosticOverflowKind)
  (:tokio-max-blocking-threads        :u32)
  (:tokio-worker-stack-bytes          :u64)
  (:tokio-thread-keep-alive-ms        :u32)
  (:install-os-signal-cancel?         :bool)
  (:rayon-stack-bytes                 :u64)
  (:rayon-thread-name-prefix          :string))

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %resolve-memory-policy-form (val)
    (cl:case val
      (:bounded-allocation 'effect:PolicyBoundedAllocation)
      (:prepared-reuse     'effect:PolicyPreparedReuse)
      (cl:otherwise
       (cl:if (cl:keywordp val)
              (cl:error "runtime-policy: unknown :memory-policy ~S (expected :bounded-allocation :prepared-reuse)" val)
              val))))

  (cl:defun %resolve-panic-overflow-form (val)
    (cl:case val
      (:utf8-prefix 'effect:PanicOverflowUtf8Prefix)
      (:summary     'effect:PanicOverflowSummary)
      (cl:otherwise
       (cl:if (cl:keywordp val)
              (cl:error "runtime-policy: unknown :panic-message-overflow ~S (expected :utf8-prefix :summary)" val)
              val))))

  (cl:defun %resolve-diag-overflow-form (val)
    (cl:case val
      (:discard-oldest 'effect:DiagOverflowDiscardOldest)
      (:discard-newest 'effect:DiagOverflowDiscardNewest)
      (cl:otherwise
       (cl:if (cl:keywordp val)
              (cl:error "runtime-policy: unknown :diagnostic-overflow ~S (expected :discard-oldest :discard-newest)" val)
              val))))

  (cl:defun %resolve-policy-bool-form (v)
    (cl:cond
      ((cl:or (cl:eq v cl:t) (cl:eq v :true) (cl:eq v 'coalton:True))   'coalton:True)
      ((cl:or (cl:null v) (cl:eq v :false) (cl:eq v 'coalton:False))    'coalton:False)
      (cl:t v))))

(rt:defmacro! runtime-policy
    (cl:&key (memory-policy :bounded-allocation)
             (custom-alignment 0)
             (provider-drain-observers ffi:+default-provider-drain-observers+)
             (event-ring-cleanup-entries ffi:+default-event-ring-cleanup-entries+)
             (run-frames-cancellation-listeners ffi:+default-run-frames-cancellation-listeners+)
             (run-frames-child-groups 0)
             (panic-message-overflow :utf8-prefix)
             (inflight-capacity 0)
             (teardown-task-abort-ms ffi:+default-teardown-task-abort-ms+)
             (teardown-drain-timeout-ms ffi:+default-teardown-drain-timeout-ms+)
             (diagnostic-overflow :discard-oldest)
             (tokio-max-blocking-threads 0)
             (tokio-worker-stack-bytes 0)
             (tokio-thread-keep-alive-ms 0)
             (install-os-signal-cancel 'coalton:False)
             (rayon-stack-bytes 0)
             (rayon-thread-name-prefix ""))
  "Data-driven Clojure/Malli builder for `RuntimePolicyConfig`, eagerly validated via ACL2
Domain 16 `mandrill-formal-kernels:validate-runtime-policy-kernel`."
  `(effect::%make-runtime-policy-config
    ,(%resolve-memory-policy-form memory-policy)
    ,custom-alignment
    ,provider-drain-observers
    ,event-ring-cleanup-entries
    ,run-frames-cancellation-listeners
    ,run-frames-child-groups
    ,(%resolve-panic-overflow-form panic-message-overflow)
    ,inflight-capacity
    ,teardown-task-abort-ms
    ,teardown-drain-timeout-ms
    ,(%resolve-diag-overflow-form diagnostic-overflow)
    ,tokio-max-blocking-threads
    ,tokio-worker-stack-bytes
    ,tokio-thread-keep-alive-ms
    ,(%resolve-policy-bool-form install-os-signal-cancel)
    ,rayon-stack-bytes
    ,rayon-thread-name-prefix))

;; Telemetry Records ----------------------------------------------------------

(def-record RegionUsage (:prefix region-usage)
  (:reserved             :u64)
  (:committed            :u64)
  (:retained-backing     :u64)
  (:high-water-retained  :u64)
  (:active-payload       :u64)
  (:active-backing       :u64)
  (:high-water-backing   :u64)
  (:active-allocations   :u64)
  (:rejected-allocations :u64))

(def-record MemoryReportFull (:prefix memory-report)
  (:reserved          :u64)
  (:committed         :u64)
  (:backing           :u64)
  (:control           :u64)
  (:partition-storage :u64)
  (:padding           :u64)
  (:unassigned        :u64)
  (:alignment         :u64))

(def-record SlotPoolUsage (:prefix slot-pool-usage)
  (:capacity          :u64)
  (:active            :u64)
  (:high-water-active :u64)
  (:retired           :u64)
  (:closed?           :bool)
  (:attempts          :u64)
  (:refusals          :u64))

(def-record RunFramesUsage (:prefix run-frames-usage)
  (:work                SlotPoolUsage)
  (:cleanup             SlotPoolUsage)
  (:cancellations       (:opt SlotPoolUsage))
  (:child-cancellations (:opt SlotPoolUsage)))

(def-record ProgramAllocatorUsage (:prefix program-allocator-usage)
  (:allocation-calls           :u64)
  (:refused-calls              :u64)
  (:deallocation-calls         :u64)
  (:live-payload               :u64)
  (:high-water-payload         :u64)
  (:bootstrap-reserved         :u64)
  (:process-reserved           :u64)
  (:bootstrap-allocation-calls :u64)
  (:bootstrap-refused-calls    :u64)
  (:bootstrap-live-payload     :u64)
  (:process-allocation-calls   :u64)
  (:process-refused-calls      :u64)
  (:process-live-payload       :u64))

(def-record SlotPoolConfig (:accessors cl:nil :builder slot-pool-config)
  (:count     :ufix :default 2)
  (:buf-bytes :ufix :default (effect:bytes 64 b)))

(def-record FramePoolConfig (:accessors cl:nil :builder frame-pool-config)
  (:count       :ufix :default 2)
  (:frame-bytes :ufix :default (effect:bytes 64 b))
  (:align       :ufix :default 8))

(def-record NativeDomainConfig (:accessors cl:nil :builder native-domain-config)
  (:class-bytes :ufix :default (effect:bytes 64 b))
  (:align       :ufix :default 8)
  (:slots       :ufix :default 2))

;; Nominal Sealed Regional Resource Handles -----------------------------------

(def-id MemoryScope          :u64 :sealed cl:t :raw memory-scope-id     :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id RegionalBuffer       :u64 :sealed cl:t :raw regional-buffer-id  :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id SharedRegionalBuffer :u64 :sealed cl:t :raw shared-buffer-id    :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id RegionalText         :u64 :sealed cl:t :raw regional-text-id    :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id RegionalSlotPool     :u64 :sealed cl:t :raw slot-pool-id        :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id RegionalFramePool    :u64 :sealed cl:t :raw frame-pool-id       :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id RegionalFrame        :u64 :sealed cl:t :raw regional-frame-id   :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id NativeAllocDomain    :u64 :sealed cl:t :raw native-domain-id    :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id NativeAlloc          :u64 :sealed cl:t :raw native-alloc-id     :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)

(coalton-toplevel

  ;; Policy Validation, Policy-Aware Creation, & `op-cancel` ------------------

  (declare %make-runtime-policy-config
           (MemoryPolicyKind * U64 * U32 * U32 * U32 * U32 * PanicOverflowKind *
            U32 * U32 * U32 * DiagnosticOverflowKind * U32 * U64 * U32 * Boolean * U64 * String
            -> (Result RuntimeError RuntimePolicyConfig)))
  (define (%make-runtime-policy-config
           mem-pol custom-align drain-obs cleanup-entries cancel-listeners child-groups
           panic-ov inflight-cap abort-ms drain-ms diag-ov max-blocking worker-stack
           keep-alive-ms os-sig rayon-stack rayon-prefix)
    (let ((mp-code (memory-policy-kind-code mem-pol))
          (po-code (panic-overflow-kind-code panic-ov))
          (do-code (diagnostic-overflow-kind-code diag-ov))
          (sig-code (if os-sig (the U32 1) (the U32 0))))
      (match (lisp (-> (Result String Unit))
                   (mp-code custom-align drain-obs cleanup-entries cancel-listeners child-groups
                    po-code inflight-cap abort-ms drain-ms do-code max-blocking worker-stack
                    keep-alive-ms sig-code rayon-stack rayon-prefix)
               (cl:let ((res (mandrill-formal-kernels:validate-runtime-policy-kernel
                              mp-code custom-align drain-obs cleanup-entries cancel-listeners child-groups
                              po-code inflight-cap abort-ms drain-ms do-code max-blocking worker-stack
                              keep-alive-ms sig-code rayon-stack)))
                 (cl:cond
                   ((cl:not (cl:eq (cl:first res) :ok))
                    (rt:make-result-err (cl:format cl:nil "runtime-policy rejected by ACL2 kernel: ~S" (cl:second res))))
                   ((cl:find (cl:code-char 0) rayon-prefix)
                    (rt:make-result-err "runtime-policy: rayon-thread-name-prefix must not contain NUL bytes"))
                   (cl:t (rt:make-result-ok rt:*coalton-unit*)))))
        ((Err msg) (Err (RtInvalidConfig msg)))
        ((Ok _)
         (Ok (RuntimePolicyConfig
              mem-pol custom-align drain-obs cleanup-entries cancel-listeners child-groups
              panic-ov inflight-cap abort-ms drain-ms diag-ov max-blocking worker-stack
              keep-alive-ms os-sig rayon-stack rayon-prefix))))))

  (declare %policy->ffi-struct (RuntimePolicyConfig -> RawVal))
  (define (%policy->ffi-struct pol)
    (let ((mp (memory-policy-kind-code (.memory-policy pol)))
          (ca (.custom-alignment pol))
          (pdo (.provider-drain-observers pol))
          (erce (.event-ring-cleanup-entries pol))
          (rfcl (.run-frames-cancellation-listeners pol))
          (rfcg (.run-frames-child-groups pol))
          (pmo (panic-overflow-kind-code (.panic-message-overflow pol)))
          (ic (.inflight-capacity pol))
          (ttam (.teardown-task-abort-ms pol))
          (tdtm (.teardown-drain-timeout-ms pol))
          (do-c (diagnostic-overflow-kind-code (.diagnostic-overflow pol)))
          (tmbt (.tokio-max-blocking-threads pol))
          (twsb (.tokio-worker-stack-bytes pol))
          (ttka (.tokio-thread-keep-alive-ms pol))
          (iosc (if (.install-os-signal-cancel? pol) (the U32 1) (the U32 0)))
          (rsb (.rayon-stack-bytes pol))
          (rtnp (.rayon-thread-name-prefix pol)))
      (lisp (-> RawVal)
            (mp ca pdo erce rfcl rfcg pmo ic ttam tdtm do-c tmbt twsb ttka iosc rsb rtnp)
        (ffi:make-runtime-policy-config
         :memory-policy mp :custom-alignment ca
         :provider-drain-observers pdo :event-ring-cleanup-entries erce
         :run-frames-cancellation-listeners rfcl :run-frames-child-groups rfcg
         :panic-message-overflow pmo :inflight-capacity ic
         :teardown-task-abort-ms ttam :teardown-drain-timeout-ms tdtm
         :diagnostic-overflow do-c :tokio-max-blocking-threads tmbt
         :tokio-worker-stack-bytes twsb :tokio-thread-keep-alive-ms ttka
         :install-os-signal-cancel iosc :rayon-stack-bytes rsb
         :rayon-thread-name-prefix rtnp))))

  (declare runtime-create-with-policy (RawVal * RuntimePolicyConfig -> (Result RuntimeError RuntimeHandle)))
  (define (runtime-create-with-policy budget-plist policy)
    "Create a budgeted `RuntimeHandle` with explicit ACL2-validated `RuntimePolicyConfig`."
    (let ((pol-raw (%policy->ffi-struct policy)))
      (match (lisp (-> (Result I32 RawVal)) (budget-plist pol-raw)
               (rt:ffi-result (rt:ffi-runtime-create-with-policy budget-plist pol-raw)))
        ((Ok raw) (Ok (%wrap-runtime-handle raw)))
        ((Err st) (Err (runtime-error-from-status st "runtime-create-with-policy"))))))

  (declare run-budget-with-policy
           (RawVal * RuntimePolicyConfig * SchedulerConfig *
            (RuntimeHandle * CancellationToken -> :r) * (Effect :r :e :a)
            -> (Result RuntimeError (Tuple (Exit :e :a) ShutdownReport))))
  (define (run-budget-with-policy budget-plist policy cfg make-env eff)
    "Create runtime with `policy`, execute `eff` on cooperative scheduler, destroy cleanly, return `(Tuple exit report)`."
    (do
      (rt-h <- (runtime-create-with-policy budget-plist policy))
      (let cancel-tok  = (%wrap-cancel-token (lisp (-> RawVal) () (rt:make-cancellation-token))))
      (let run-res     = (run-effect-with-runtime rt-h cfg eff (make-env rt-h cancel-tok)))
      (let destroy-res = (runtime-destroy rt-h))
      (match (Tuple run-res destroy-res)
        ((Tuple (Err run-err) _)           (Err run-err))
        ((Tuple (Ok _)        (Err d-err)) (Err d-err))
        ((Tuple (Ok exit-val) (Ok report)) (Ok (Tuple exit-val report))))))

  ;; Struct Unpacking Helpers -------------------------------------------------

  (declare %unpack-region-usage (RawVal -> RegionUsage))
  (define (%unpack-region-usage u)
    (RegionUsage
     (lisp (-> U64) (u) (ffi:region-usage-reserved u))
     (lisp (-> U64) (u) (ffi:region-usage-committed u))
     (lisp (-> U64) (u) (ffi:region-usage-retained-backing u))
     (lisp (-> U64) (u) (ffi:region-usage-high-water-retained u))
     (lisp (-> U64) (u) (ffi:region-usage-active-payload u))
     (lisp (-> U64) (u) (ffi:region-usage-active-backing u))
     (lisp (-> U64) (u) (ffi:region-usage-high-water-backing u))
     (lisp (-> U64) (u) (ffi:region-usage-active-allocations u))
     (lisp (-> U64) (u) (ffi:region-usage-rejected-allocations u))))

  (declare %unpack-memory-report-full (RawVal -> MemoryReportFull))
  (define (%unpack-memory-report-full r)
    (MemoryReportFull
     (lisp (-> U64) (r) (ffi:memory-report-full-reserved r))
     (lisp (-> U64) (r) (ffi:memory-report-full-committed r))
     (lisp (-> U64) (r) (ffi:memory-report-full-backing r))
     (lisp (-> U64) (r) (ffi:memory-report-full-control r))
     (lisp (-> U64) (r) (ffi:memory-report-full-partition-storage r))
     (lisp (-> U64) (r) (ffi:memory-report-full-padding r))
     (lisp (-> U64) (r) (ffi:memory-report-full-unassigned r))
     (lisp (-> U64) (r) (ffi:memory-report-full-alignment r))))

  (declare %unpack-slot-pool-usage (RawVal -> SlotPoolUsage))
  (define (%unpack-slot-pool-usage s)
    (SlotPoolUsage
     (lisp (-> U64) (s) (ffi:slot-pool-usage-capacity s))
     (lisp (-> U64) (s) (ffi:slot-pool-usage-active s))
     (lisp (-> U64) (s) (ffi:slot-pool-usage-high-water-active s))
     (lisp (-> U64) (s) (ffi:slot-pool-usage-retired s))
     (lisp (-> Boolean) (s) (cl:not (cl:zerop (ffi:slot-pool-usage-closed s))))
     (lisp (-> U64) (s) (ffi:slot-pool-usage-attempts s))
     (lisp (-> U64) (s) (ffi:slot-pool-usage-refusals s))))

  (declare %unpack-run-frames-usage (RawVal -> RunFramesUsage))
  (define (%unpack-run-frames-usage r)
    (let ((work (%unpack-slot-pool-usage (lisp (-> RawVal) (r) (ffi:run-frames-usage-work r))))
          (cleanup (%unpack-slot-pool-usage (lisp (-> RawVal) (r) (ffi:run-frames-usage-cleanup r))))
          (has-c (lisp (-> Boolean) (r) (cl:not (cl:zerop (ffi:run-frames-usage-has-cancellations r)))))
          (has-cc (lisp (-> Boolean) (r) (cl:not (cl:zerop (ffi:run-frames-usage-has-child-cancellations r))))))
      (RunFramesUsage
       work
       cleanup
       (if has-c
           (Some (%unpack-slot-pool-usage (lisp (-> RawVal) (r) (ffi:run-frames-usage-cancellations r))))
           None)
       (if has-cc
           (Some (%unpack-slot-pool-usage (lisp (-> RawVal) (r) (ffi:run-frames-usage-child-cancellations r))))
           None))))

  (declare %unpack-program-allocator-usage (RawVal -> ProgramAllocatorUsage))
  (define (%unpack-program-allocator-usage p)
    (ProgramAllocatorUsage
     (lisp (-> U64) (p) (ffi:program-allocator-usage-allocation-calls p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-refused-calls p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-deallocation-calls p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-live-payload p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-high-water-payload p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-bootstrap-reserved p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-process-reserved p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-bootstrap-allocation-calls p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-bootstrap-refused-calls p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-bootstrap-live-payload p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-process-allocation-calls p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-process-refused-calls p))
     (lisp (-> U64) (p) (ffi:program-allocator-usage-process-live-payload p)))))

;; Bidirectional Cancellation, Telemetry, Diagnostics, & PreparedConsole ------

(def-ffi-effect op-cancel ((op-id :u64) -> :unit)
  :cap HasRuntime :handle runtime-handle :status cl:t
  :err RuntimeError :err-fn runtime-error-from-status :ctx "op-cancel"
  :lisp (rt:ffi-op-cancel rt-raw op-id))

(def-ffi-effect diagnostics-record ((message :string) -> :unit)
  :cap HasRuntime :handle runtime-handle :status cl:t
  :err RuntimeError :err-fn runtime-error-from-status :ctx "diagnostics-record"
  :lisp (ffi:effect-diagnostics-record rt-raw message))

(def-ffi-effect diagnostics-drain (-> :string)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "diagnostics-drain"
  :lisp (ffi:effect-diagnostics-drain rt-raw))

(def-ffi-effect diagnostics-discarded (-> :u64)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "diagnostics-discarded"
  :lisp (ffi:effect-diagnostics-discarded rt-raw))

(coalton-toplevel

  (declare runtime-region-usage (HasRuntime :r => MemoryRegion -> (Effect :r RuntimeError RegionUsage)))
  (define (runtime-region-usage region)
    (let ((idx (memory-region-code region)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "runtime-region-usage"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw idx)
                           (rt:ffi-result (ffi:runtime-region-usage rt-raw idx))))))
        (eff-succeed (%unpack-region-usage raw)))))

  (declare runtime-memory-report-full (HasRuntime :r => Void -> (Effect :r RuntimeError MemoryReportFull)))
  (define (runtime-memory-report-full)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (raw <- (from-ffi-rt runtime-error-from-status rt-raw "runtime-memory-report-full"
                (fn () (lisp (-> (Result I32 RawVal)) (rt-raw)
                         (rt:ffi-result (ffi:runtime-memory-report-full rt-raw))))))
      (eff-succeed (%unpack-memory-report-full raw))))

  (declare runtime-run-frames-usage (HasRuntime :r => Void -> (Effect :r RuntimeError RunFramesUsage)))
  (define (runtime-run-frames-usage)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (raw <- (from-ffi-rt runtime-error-from-status rt-raw "runtime-run-frames-usage"
                (fn () (lisp (-> (Result I32 RawVal)) (rt-raw)
                         (rt:ffi-result (ffi:runtime-run-frames-usage rt-raw))))))
      (eff-succeed (%unpack-run-frames-usage raw))))

  (declare runtime-program-allocator-usage (HasRuntime :r => Void -> (Effect :r RuntimeError ProgramAllocatorUsage)))
  (define (runtime-program-allocator-usage)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (raw <- (from-ffi-rt runtime-error-from-status rt-raw "runtime-program-allocator-usage"
                (fn () (lisp (-> (Result I32 RawVal)) (rt-raw)
                         (rt:ffi-result (ffi:runtime-program-allocator-usage rt-raw))))))
      (eff-succeed (%unpack-program-allocator-usage raw))))

  (declare prepared-console-write (HasRuntime :r => ConsoleChannel * String -> (Effect :r RuntimeError Unit)))
  (define (prepared-console-write channel message)
    (let ((ch-code (console-channel-code channel)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "prepared-console-write"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw ch-code message)
                   (rt:ffi-status (ffi:effect-console-write rt-raw ch-code message))))))))

  ;; Managed Regional `MemoryScope` -------------------------------------------

  (declare memory-scope-create (HasRuntime :r => U64 * MemoryPolicyKind * U64 -> (Effect :r RuntimeError MemoryScope)))
  (define (memory-scope-create num-bytes policy alignment)
    (let ((pol-code (memory-policy-kind-code policy)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "memory-scope-create"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw num-bytes pol-code alignment)
                          (rt:ffi-result (ffi:memory-scope-create rt-raw num-bytes
                                                                  :memory-policy pol-code
                                                                  :alignment alignment))))))
        (eff-succeed (%MemoryScope id)))))

  (declare memory-scope-seal (HasRuntime :r => MemoryScope -> (Effect :r RuntimeError Unit)))
  (define (memory-scope-seal scope)
    (let ((sid (memory-scope-id scope)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "memory-scope-seal"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid)
                   (rt:ffi-status (ffi:memory-scope-seal rt-raw sid))))))))

  (declare memory-scope-report (HasRuntime :r => MemoryScope -> (Effect :r RuntimeError MemoryReportFull)))
  (define (memory-scope-report scope)
    (let ((sid (memory-scope-id scope)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "memory-scope-report"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw sid)
                           (rt:ffi-result (ffi:memory-scope-report rt-raw sid))))))
        (eff-succeed (%unpack-memory-report-full raw)))))

  (declare memory-scope-usage (HasRuntime :r => MemoryScope -> (Effect :r RuntimeError RegionUsage)))
  (define (memory-scope-usage scope)
    (let ((sid (memory-scope-id scope)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "memory-scope-usage"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw sid)
                           (rt:ffi-result (ffi:memory-scope-usage rt-raw sid 0))))))
        (eff-succeed (%unpack-region-usage raw)))))

  (declare memory-scope-close (HasRuntime :r => MemoryScope -> (Effect :r RuntimeError Unit)))
  (define (memory-scope-close scope)
    (let ((sid (memory-scope-id scope)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "memory-scope-close"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid)
                   (rt:ffi-status (ffi:memory-scope-close rt-raw sid))))))))

  (declare memory-scope-destroy (HasRuntime :r => MemoryScope -> (Effect :r RuntimeError Unit)))
  (define (memory-scope-destroy scope)
    (let ((sid (memory-scope-id scope)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "memory-scope-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid)
                   (rt:ffi-status (ffi:memory-scope-destroy rt-raw sid))))))))

  (declare with-memory-scope
           (HasRuntime :r => U64 * MemoryPolicyKind * U64 * (MemoryScope -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-memory-scope num-bytes policy alignment use-fn)
    "Bracket creating a managed `MemoryScope` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (memory-scope-create num-bytes policy alignment)
     (fn (sc _) (eff-ignore (memory-scope-destroy sc)))
     use-fn))

  ;; Regional `Buffer` / `SharedBuffer` / `Text` ------------------------------

  (declare regional-buffer-alloc (HasRuntime :r => MemoryScope * UFix -> (Effect :r RuntimeError RegionalBuffer)))
  (define (regional-buffer-alloc scope capacity)
    (let ((sid (memory-scope-id scope)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "regional-buffer-alloc"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw sid capacity)
                          (rt:ffi-result (ffi:memory-buffer-alloc rt-raw sid capacity))))))
        (eff-succeed (%RegionalBuffer id)))))

  (declare regional-buffer-write (HasRuntime :r => RegionalBuffer * Octets -> (Effect :r RuntimeError Unit)))
  (define (regional-buffer-write buf data)
    (let ((bid (regional-buffer-id buf)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "regional-buffer-write"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw bid data)
                   (rt:ffi-status (ffi:memory-buffer-write rt-raw bid data))))))))

  (declare regional-buffer-read (HasRuntime :r => RegionalBuffer -> (Effect :r RuntimeError Octets)))
  (define (regional-buffer-read buf)
    (let ((bid (regional-buffer-id buf)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "regional-buffer-read"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw bid)
                   (rt:ffi-result (ffi:memory-buffer-read rt-raw bid :capacity 0 :as-string cl:nil))))))))

  (declare regional-buffer-share (HasRuntime :r => RegionalBuffer -> (Effect :r RuntimeError SharedRegionalBuffer)))
  (define (regional-buffer-share buf)
    (let ((bid (regional-buffer-id buf)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "regional-buffer-share"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw bid)
                          (rt:ffi-result (ffi:memory-buffer-share rt-raw bid))))))
        (eff-succeed (%SharedRegionalBuffer id)))))

  (declare shared-buffer-clone (HasRuntime :r => SharedRegionalBuffer -> (Effect :r RuntimeError SharedRegionalBuffer)))
  (define (shared-buffer-clone shared)
    (let ((sid (shared-buffer-id shared)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "shared-buffer-clone"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw sid)
                          (rt:ffi-result (ffi:memory-buffer-share-clone rt-raw sid))))))
        (eff-succeed (%SharedRegionalBuffer id)))))

  (declare shared-buffer-read (HasRuntime :r => SharedRegionalBuffer -> (Effect :r RuntimeError Octets)))
  (define (shared-buffer-read shared)
    (let ((sid (shared-buffer-id shared)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "shared-buffer-read"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw sid)
                   (rt:ffi-result (ffi:memory-buffer-read rt-raw sid :capacity 0 :as-string cl:nil))))))))

  (declare shared-buffer-release (HasRuntime :r => SharedRegionalBuffer -> (Effect :r RuntimeError Unit)))
  (define (shared-buffer-release shared)
    (let ((sid (shared-buffer-id shared)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "shared-buffer-release"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid)
                   (rt:ffi-status (ffi:memory-buffer-release rt-raw sid))))))))

  (declare regional-buffer-release (HasRuntime :r => RegionalBuffer -> (Effect :r RuntimeError Unit)))
  (define (regional-buffer-release buf)
    (let ((bid (regional-buffer-id buf)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "regional-buffer-release"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw bid)
                   (rt:ffi-status (ffi:memory-buffer-release rt-raw bid))))))))

  (declare with-regional-buffer
           (HasRuntime :r => MemoryScope * UFix * (RegionalBuffer -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-regional-buffer scope capacity use-fn)
    "Bracket allocating a `RegionalBuffer` and releasing it uninterruptibly on every `Exit`."
    (eff-bracket
     (regional-buffer-alloc scope capacity)
     (fn (buf _) (eff-ignore (regional-buffer-release buf)))
     use-fn))

  (declare regional-text-alloc (HasRuntime :r => MemoryScope * UFix -> (Effect :r RuntimeError RegionalText)))
  (define (regional-text-alloc scope capacity)
    (let ((sid (memory-scope-id scope)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "regional-text-alloc"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw sid capacity)
                          (rt:ffi-result (ffi:memory-text-alloc rt-raw sid capacity))))))
        (eff-succeed (%RegionalText id)))))

  (declare regional-text-push (HasRuntime :r => RegionalText * String -> (Effect :r RuntimeError Unit)))
  (define (regional-text-push txt str-val)
    (let ((tid (regional-text-id txt)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "regional-text-push"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw tid str-val)
                   (rt:ffi-status (ffi:memory-text-push rt-raw tid str-val))))))))

  (declare regional-text-read (HasRuntime :r => RegionalText -> (Effect :r RuntimeError String)))
  (define (regional-text-read txt)
    (let ((tid (regional-text-id txt)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "regional-text-read"
          (fn () (lisp (-> (Result I32 String)) (rt-raw tid)
                   (rt:ffi-result (ffi:memory-text-read rt-raw tid))))))))

  (declare regional-text-release (HasRuntime :r => RegionalText -> (Effect :r RuntimeError Unit)))
  (define (regional-text-release txt)
    (let ((tid (regional-text-id txt)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "regional-text-release"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw tid)
                   (rt:ffi-status (ffi:memory-text-release rt-raw tid))))))))

  (declare with-regional-text
           (HasRuntime :r => MemoryScope * UFix * (RegionalText -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-regional-text scope capacity use-fn)
    "Bracket allocating a `RegionalText` and releasing it uninterruptibly on every `Exit`."
    (eff-bracket
     (regional-text-alloc scope capacity)
     (fn (txt _) (eff-ignore (regional-text-release txt)))
     use-fn))

  ;; Regional `SlotPool<Buffer>` ----------------------------------------------

  (declare slot-pool-create (HasRuntime :r => MemoryScope * UFix * UFix -> (Effect :r RuntimeError RegionalSlotPool)))
  (define (slot-pool-create scope count buf-bytes)
    (let ((sid (memory-scope-id scope)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "slot-pool-create"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw sid count buf-bytes)
                          (rt:ffi-result (ffi:memory-slot-pool-create rt-raw sid count buf-bytes))))))
        (eff-succeed (%RegionalSlotPool id)))))

  (declare slot-pool-checkout (HasRuntime :r => RegionalSlotPool -> (Effect :r RuntimeError RegionalBuffer)))
  (define (slot-pool-checkout pool)
    (let ((pid (slot-pool-id pool)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "slot-pool-checkout"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw pid)
                          (rt:ffi-result (ffi:memory-slot-pool-checkout rt-raw pid))))))
        (eff-succeed (%RegionalBuffer id)))))

  (declare slot-pool-usage (HasRuntime :r => RegionalSlotPool -> (Effect :r RuntimeError SlotPoolUsage)))
  (define (slot-pool-usage pool)
    (let ((pid (slot-pool-id pool)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "slot-pool-usage"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw pid)
                           (rt:ffi-result (ffi:memory-slot-pool-usage rt-raw pid))))))
        (eff-succeed (%unpack-slot-pool-usage raw)))))

  (declare slot-pool-close (HasRuntime :r => RegionalSlotPool -> (Effect :r RuntimeError Unit)))
  (define (slot-pool-close pool)
    (let ((pid (slot-pool-id pool)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "slot-pool-close"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw pid)
                   (rt:ffi-status (ffi:memory-slot-pool-close rt-raw pid))))))))

  (declare slot-pool-destroy (HasRuntime :r => RegionalSlotPool -> (Effect :r RuntimeError Unit)))
  (define (slot-pool-destroy pool)
    (let ((pid (slot-pool-id pool)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "slot-pool-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw pid)
                   (rt:ffi-status (ffi:memory-slot-pool-destroy rt-raw pid))))))))

  (declare with-slot-pool
           (HasRuntime :r => MemoryScope * SlotPoolConfig * (RegionalSlotPool -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-slot-pool scope cfg use-fn)
    "Bracket creating a `RegionalSlotPool`, closing and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (slot-pool-create scope (.count cfg) (.buf-bytes cfg))
     (fn (pool _) (eff-ensuring (eff-ignore (slot-pool-close pool))
                                (eff-ignore (slot-pool-destroy pool))))
     use-fn))

  ;; Regional `FramePool` -----------------------------------------------------

  (declare frame-pool-create (HasRuntime :r => MemoryScope * UFix * UFix * UFix -> (Effect :r RuntimeError RegionalFramePool)))
  (define (frame-pool-create scope count frame-bytes frame-align)
    (let ((sid (memory-scope-id scope)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "frame-pool-create"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw sid count frame-bytes frame-align)
                          (rt:ffi-result (ffi:memory-frame-pool-create rt-raw sid count frame-bytes frame-align))))))
        (eff-succeed (%RegionalFramePool id)))))

  (declare frame-pool-reserve (HasRuntime :r => RegionalFramePool -> (Effect :r RuntimeError RegionalFrame)))
  (define (frame-pool-reserve pool)
    (let ((pid (frame-pool-id pool)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "frame-pool-reserve"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw pid)
                          (rt:ffi-result (ffi:memory-frame-pool-reserve rt-raw pid))))))
        (eff-succeed (%RegionalFrame id)))))

  (declare frame-write (HasRuntime :r => RegionalFrame * Octets -> (Effect :r RuntimeError Unit)))
  (define (frame-write frame data)
    (let ((fid (regional-frame-id frame)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "frame-write"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw fid data)
                   (rt:ffi-status (ffi:memory-frame-write rt-raw fid data))))))))

  (declare frame-read (HasRuntime :r => RegionalFrame -> (Effect :r RuntimeError Octets)))
  (define (frame-read frame)
    (let ((fid (regional-frame-id frame)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "frame-read"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw fid)
                   (rt:ffi-result (ffi:memory-frame-read rt-raw fid :capacity 0 :as-string cl:nil))))))))

  (declare frame-release (HasRuntime :r => RegionalFrame -> (Effect :r RuntimeError Unit)))
  (define (frame-release frame)
    (let ((fid (regional-frame-id frame)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "frame-release"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw fid)
                   (rt:ffi-status (ffi:memory-frame-release rt-raw fid))))))))

  (declare frame-pool-usage (HasRuntime :r => RegionalFramePool -> (Effect :r RuntimeError SlotPoolUsage)))
  (define (frame-pool-usage pool)
    (let ((pid (frame-pool-id pool)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "frame-pool-usage"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw pid)
                           (rt:ffi-result (ffi:memory-frame-pool-usage rt-raw pid))))))
        (eff-succeed (%unpack-slot-pool-usage raw)))))

  (declare frame-pool-close (HasRuntime :r => RegionalFramePool -> (Effect :r RuntimeError Unit)))
  (define (frame-pool-close pool)
    (let ((pid (frame-pool-id pool)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "frame-pool-close"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw pid)
                   (rt:ffi-status (ffi:memory-frame-pool-close rt-raw pid))))))))

  (declare frame-pool-destroy (HasRuntime :r => RegionalFramePool -> (Effect :r RuntimeError Unit)))
  (define (frame-pool-destroy pool)
    (let ((pid (frame-pool-id pool)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "frame-pool-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw pid)
                   (rt:ffi-status (ffi:memory-frame-pool-destroy rt-raw pid))))))))

  (declare with-frame-pool
           (HasRuntime :r => MemoryScope * FramePoolConfig * (RegionalFramePool -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-frame-pool scope cfg use-fn)
    "Bracket creating a `RegionalFramePool`, closing and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (frame-pool-create scope (.count cfg) (.frame-bytes cfg) (.align cfg))
     (fn (pool _) (eff-ensuring (eff-ignore (frame-pool-close pool))
                                (eff-ignore (frame-pool-destroy pool))))
     use-fn))

  ;; Regional `NativeAllocationDomain` ----------------------------------------

  (declare native-domain-create (HasRuntime :r => MemoryScope * UFix * UFix * UFix -> (Effect :r RuntimeError NativeAllocDomain)))
  (define (native-domain-create scope class-bytes class-align slots)
    (let ((sid (memory-scope-id scope)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "native-domain-create"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw sid class-bytes class-align slots)
                          (rt:ffi-result (ffi:memory-native-domain-create rt-raw sid class-bytes class-align slots))))))
        (eff-succeed (%NativeAllocDomain id)))))

  (declare native-domain-alloc (HasRuntime :r => NativeAllocDomain * UFix * UFix -> (Effect :r RuntimeError NativeAlloc)))
  (define (native-domain-alloc domain num-bytes align)
    (let ((did (native-domain-id domain)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "native-domain-alloc"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw did num-bytes align)
                          (rt:ffi-result (ffi:memory-native-domain-alloc rt-raw did num-bytes align))))))
        (eff-succeed (%NativeAlloc id)))))

  (declare native-alloc-write (HasRuntime :r => NativeAlloc * Octets -> (Effect :r RuntimeError Unit)))
  (define (native-alloc-write alloc data)
    (let ((aid (native-alloc-id alloc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "native-alloc-write"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw aid data)
                   (rt:ffi-status (ffi:memory-native-alloc-write rt-raw aid data))))))))

  (declare native-alloc-read (HasRuntime :r => NativeAlloc -> (Effect :r RuntimeError Octets)))
  (define (native-alloc-read alloc)
    (let ((aid (native-alloc-id alloc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "native-alloc-read"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw aid)
                   (rt:ffi-result (ffi:memory-native-alloc-read rt-raw aid :capacity 0 :as-string cl:nil))))))))

  (declare native-alloc-release (HasRuntime :r => NativeAlloc -> (Effect :r RuntimeError Unit)))
  (define (native-alloc-release alloc)
    (let ((aid (native-alloc-id alloc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "native-alloc-release"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw aid)
                   (rt:ffi-status (ffi:memory-native-alloc-release rt-raw aid))))))))

  (declare with-native-alloc
           (HasRuntime :r => NativeAllocDomain * UFix * UFix * (NativeAlloc -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-native-alloc domain num-bytes align use-fn)
    "Bracket allocating a `NativeAlloc` from `domain` and releasing it uninterruptibly on every `Exit`."
    (eff-bracket
     (native-domain-alloc domain num-bytes align)
     (fn (alloc _) (eff-ignore (native-alloc-release alloc)))
     use-fn))

  (declare native-domain-close (HasRuntime :r => NativeAllocDomain -> (Effect :r RuntimeError Unit)))
  (define (native-domain-close domain)
    (let ((did (native-domain-id domain)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "native-domain-close"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw did)
                   (rt:ffi-status (ffi:memory-native-domain-close rt-raw did))))))))

  (declare native-domain-destroy (HasRuntime :r => NativeAllocDomain -> (Effect :r RuntimeError Unit)))
  (define (native-domain-destroy domain)
    (let ((did (native-domain-id domain)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "native-domain-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw did)
                   (rt:ffi-status (ffi:memory-native-domain-destroy rt-raw did))))))))

  (declare with-native-domain
           (HasRuntime :r => MemoryScope * NativeDomainConfig * (NativeAllocDomain -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-native-domain scope cfg use-fn)
    "Bracket creating a `NativeAllocDomain`, closing and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (native-domain-create scope (.class-bytes cfg) (.align cfg) (.slots cfg))
     (fn (domain _) (eff-ensuring (eff-ignore (native-domain-close domain))
                                  (eff-ignore (native-domain-destroy domain))))
     use-fn)))
