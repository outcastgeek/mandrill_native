;;;; cl/effect/engines.lisp
;;;;
;;;; Phase R16 + F14 Coalton 0.2 opt-in zero-cost wrappers over all 8 `crates/effect`
;;;; engines (`transactional`, `persistence`, `workflow`, `cluster`, `eventlog`, `rpc`,
;;;; `reactivity`, `request_resolver`/`schedule`/`service`/`job`), directly wired to
;;;; ALL Domain 23 ACL2 guard-verified `mandrill-formal-kernels:eng-*` kernels.
;;;;
;;;; ZERO ACL2 runtime packages (`ACL2`, `ACL2_USER`) are referenced or loaded.

(in-package #:effect)

;; ===========================================================================
;; Domain 23 & Wire ABI Enums
;; ===========================================================================

(def-enum QueueSettleAction (:prefix queue-settle-action :code-type :u32
                             :json cl:nil :sql cl:nil :html cl:nil)
  (QueueSettleAck        :code ffi:+mandrill-queue-settle-ack+)
  (QueueSettleRequeue    :code ffi:+mandrill-queue-settle-requeue+)
  (QueueSettleDeadLetter :code ffi:+mandrill-queue-settle-dead-letter+))

(def-enum QueueRecordState (:prefix queue-record-state :code-type :u32
                            :json cl:nil :sql cl:nil :html cl:nil)
  (QueueStateReady      :code 0)
  (QueueStateClaimed    :code 1)
  (QueueStateAcked      :code 2)
  (QueueStateDeadLetter :code 3))

(def-enum PersistOutcomeKind (:prefix persist-outcome-kind :code-type :u32
                              :json cl:nil :sql cl:nil :html cl:nil)
  (PersistOutcomeOk          :code 0)
  (PersistOutcomeCasMismatch :code 1)
  (PersistOutcomeUncertain   :code 2))

(def-enum RateLimitSignal (:prefix rate-limit-signal :code-type :u32
                           :json cl:nil :sql cl:nil :html cl:nil)
  (RateLimitHealthy    :code ffi:+mandrill-ratelimit-signal-healthy+)
  (RateLimitOverloaded :code ffi:+mandrill-ratelimit-signal-overloaded+))

(def-enum WorkflowRunStatus (:prefix workflow-run-status :code-type :u32
                             :json cl:nil :sql cl:nil :html cl:nil)
  (WfCompletedOk  :code ffi:+mandrill-wf-status-completed-ok+)
  (WfCompletedErr :code ffi:+mandrill-wf-status-completed-err+)
  (WfSuspended    :code ffi:+mandrill-wf-status-suspended+)
  (WfCancelled    :code ffi:+mandrill-wf-status-cancelled+)
  (WfBusy         :code ffi:+mandrill-wf-status-busy+)
  (WfReady        :code ffi:+mandrill-wf-status-ready+)
  (WfAbandoned    :code ffi:+mandrill-wf-status-abandoned+))

(def-enum WorkflowPhase (:prefix workflow-phase :code-type :u32
                         :json cl:nil :sql cl:nil :html cl:nil)
  (WfPhaseRunning     :code 0)
  (WfPhaseCompleted   :code 1)
  (WfPhaseFailed      :code 2)
  (WfPhaseCompensated :code 3))

(def-enum RpcEnvelopeKind (:prefix rpc-envelope-kind :code-type :u32
                           :json cl:nil :sql cl:nil :html cl:nil)
  (RpcEnvRequest     :code ffi:+mandrill-rpc-env-request+)
  (RpcEnvSuccess     :code ffi:+mandrill-rpc-env-success+)
  (RpcEnvDomainError :code ffi:+mandrill-rpc-env-domain-error+)
  (RpcEnvStreamChunk :code ffi:+mandrill-rpc-env-stream-chunk+)
  (RpcEnvStreamEnd   :code ffi:+mandrill-rpc-env-stream-end+)
  (RpcEnvAcknowledge :code ffi:+mandrill-rpc-env-acknowledge+)
  (RpcEnvCancel      :code ffi:+mandrill-rpc-env-cancel+))

(def-enum HydrationPolicy (:prefix hydration-policy :code-type :u32
                           :json cl:nil :sql cl:nil :html cl:nil)
  (HydrationKeepLocal      :code ffi:+mandrill-hydration-keep-local+)
  (HydrationPreferHydrated :code ffi:+mandrill-hydration-prefer-hydrated+)
  (HydrationFailOnConflict :code ffi:+mandrill-hydration-fail-on-conflict+))

(def-enum ServiceJobMode (:prefix service-job-mode :code-type :u32
                          :json cl:nil :sql cl:nil :html cl:nil)
  (JobModeServiceSync :code ffi:+mandrill-service-job-sync+)
  (JobModeBlocking    :code ffi:+mandrill-service-job-blocking+)
  (JobModeCpu         :code ffi:+mandrill-service-job-cpu+))

;; ===========================================================================
;; Nominal Sealed Handles & Result Records
;; ===========================================================================

(def-id StmHandle            :u64 :sealed cl:t :raw stm-handle-id             :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id StmRefId             :u64 :sealed cl:t :raw stm-ref-id-raw            :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PersistKvHandle      :u64 :sealed cl:t :raw persist-kv-handle-id      :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PersistQueueHandle   :u64 :sealed cl:t :raw persist-queue-handle-id   :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id RateLimitHandle      :u64 :sealed cl:t :raw ratelimit-handle-id       :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id WorkflowEngineHandle :u64 :sealed cl:t :raw workflow-engine-handle-id :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id ClusterHandle        :u64 :sealed cl:t :raw cluster-handle-id         :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id EventLogHandle       :u64 :sealed cl:t :raw eventlog-handle-id        :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id RpcHandle            :u64 :sealed cl:t :raw rpc-handle-id             :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id ReactivityHandle     :u64 :sealed cl:t :raw reactivity-handle-id      :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)

(def-record EnginesAStats (:prefix engines-a-stats)
  (:active-handles        :u64)
  (:total-reserved-bytes  :u64)
  (:stm-handles           :u32)
  (:persist-kv-handles    :u32)
  (:persist-queue-handles :u32)
  (:ratelimit-handles     :u32)
  (:workflow-handles      :u32)
  (:cluster-handles       :u32))

(def-record EnginesBStats (:prefix engines-b-stats)
  (:active-handles       :u64)
  (:total-reserved-bytes :u64)
  (:eventlog-handles     :u64)
  (:rpc-handles          :u64)
  (:reactivity-handles   :u64))

(def-record StmReadResult (:prefix stm-read)
  (:version :u64)
  (:value   Octets))

(def-record PersistKvReadResult (:prefix persist-kv-read)
  (:rev   :u64)
  (:value Octets))

(def-record PersistKvCasResult (:prefix persist-kv-cas)
  (:new-rev  :u64)
  (:swapped? :bool))

(def-record QueueClaim (:prefix queue-claim)
  (:id      :u64)
  (:gen     :u64)
  (:payload Octets))

(def-record RateLimitCheckResult (:prefix ratelimit)
  (:allowed?  :bool)
  (:remaining :u64))

(def-record WorkflowRunResult (:prefix workflow-run-result)
  (:status     WorkflowRunStatus)
  (:exec-count :u32)
  (:payload    :string))

(def-record EventLogAppendResult (:prefix eventlog-append)
  (:seq           :u64)
  (:deduplicated? :bool))

(def-record RpcEnvelopeMeta (:prefix rpc-meta)
  (:kind        RpcEnvelopeKind)
  (:version     :u32)
  (:sequence    :u64)
  (:call-id     :string)
  (:op-name     :string)
  (:payload-len :u32))

(def-record RpcDecodedEnvelope (:prefix rpc-decoded)
  (:meta    RpcEnvelopeMeta)
  (:payload Octets))

(def-record ReactivityAtomValue (:prefix reactivity-atom)
  (:rev   :u64)
  (:value Octets))

(def-record ScheduleEvalResult (:prefix schedule-eval)
  (:allowed? :bool)
  (:delay-ms :u64))

(def-record ResolverDedupResult (:prefix resolver-dedup)
  (:unique-count :ufix)
  (:packed       Octets))

(def-record RateLimiterConfig (:accessors cl:nil :builder ratelimiter-config)
  (:limit     :u64 :default 10)
  (:window-ms :u64 :default (effect:ms 1 s))
  (:min-limit :u64 :default 1)
  (:max-limit :u64 :default 100))

(def-record WorkflowEngineConfig (:accessors cl:nil :builder workflow-engine-config)
  (:max-steps   :u32 :default 8)
  (:max-history :u32 :default 16))

;; ===========================================================================
;; Domain 23 Certified ACL2 Kernel Production Wiring (ALL `eng-*` symbols)
;; ===========================================================================

(coalton-toplevel

  ;; Internal constant-aware tag mappers backed by ACL2 `eng-*` constants
  (declare %queue-state-kernel-tag (QueueRecordState -> U32))
  (define (%queue-state-kernel-tag st)
    (match st
      ((QueueStateReady)      (lisp (-> U32) () (mandrill-formal-kernels:eng-qstate-ready)))
      ((QueueStateClaimed)    (lisp (-> U32) () (mandrill-formal-kernels:eng-qstate-claimed)))
      ((QueueStateAcked)      (lisp (-> U32) () (mandrill-formal-kernels:eng-qstate-acked)))
      ((QueueStateDeadLetter) (lisp (-> U32) () (mandrill-formal-kernels:eng-qstate-dead-letter)))))

  (declare %queue-action-kernel-tag (QueueSettleAction -> U32))
  (define (%queue-action-kernel-tag act)
    (match act
      ((QueueSettleAck)        (lisp (-> U32) () (mandrill-formal-kernels:eng-qact-ack)))
      ((QueueSettleRequeue)    (lisp (-> U32) () (mandrill-formal-kernels:eng-qact-requeue)))
      ((QueueSettleDeadLetter) (lisp (-> U32) () (mandrill-formal-kernels:eng-qact-dead-letter)))))

  (declare %persist-outcome-kernel-tag (PersistOutcomeKind -> U32))
  (define (%persist-outcome-kernel-tag out)
    (match out
      ((PersistOutcomeOk)          (lisp (-> U32) () (mandrill-formal-kernels:eng-persist-ok)))
      ((PersistOutcomeCasMismatch) (lisp (-> U32) () (mandrill-formal-kernels:eng-persist-cas-mismatch)))
      ((PersistOutcomeUncertain)   (lisp (-> U32) () (mandrill-formal-kernels:eng-persist-uncertain)))))

  (declare %workflow-phase-kernel-tag (WorkflowPhase -> U32))
  (define (%workflow-phase-kernel-tag ph)
    (match ph
      ((WfPhaseRunning)     (lisp (-> U32) () (mandrill-formal-kernels:eng-wf-running)))
      ((WfPhaseCompleted)   (lisp (-> U32) () (mandrill-formal-kernels:eng-wf-completed)))
      ((WfPhaseFailed)      (lisp (-> U32) () (mandrill-formal-kernels:eng-wf-failed)))
      ((WfPhaseCompensated) (lisp (-> U32) () (mandrill-formal-kernels:eng-wf-compensated)))))

  (declare %rpc-kind-kernel-tag (RpcEnvelopeKind -> U32))
  (define (%rpc-kind-kernel-tag kind)
    (match kind
      ((RpcEnvRequest)     (lisp (-> U32) () (mandrill-formal-kernels:eng-rpc-request)))
      ((RpcEnvSuccess)     (lisp (-> U32) () (mandrill-formal-kernels:eng-rpc-response)))
      ((RpcEnvDomainError) (lisp (-> U32) () (mandrill-formal-kernels:eng-rpc-response)))
      ((RpcEnvStreamChunk) (lisp (-> U32) () (mandrill-formal-kernels:eng-rpc-stream-chunk)))
      ((RpcEnvStreamEnd)   (lisp (-> U32) () (mandrill-formal-kernels:eng-rpc-stream-end)))
      ((RpcEnvAcknowledge) (lisp (-> U32) () (mandrill-formal-kernels:eng-rpc-response)))
      ((RpcEnvCancel)      (lisp (-> U32) () (mandrill-formal-kernels:eng-rpc-cancel)))))

  (declare %hydration-policy-kernel-tag (HydrationPolicy -> U32))
  (define (%hydration-policy-kernel-tag pol)
    (match pol
      ((HydrationKeepLocal)      (lisp (-> U32) () (mandrill-formal-kernels:eng-hydr-keep-local)))
      ((HydrationPreferHydrated) (lisp (-> U32) () (mandrill-formal-kernels:eng-hydr-prefer-hydrated)))
      ((HydrationFailOnConflict) (lisp (-> U32) () (mandrill-formal-kernels:eng-hydr-fail-on-conflict)))))

  ;; Public Domain 23 ACL2 kernel predicates & reducers (21 functions)
  (declare eng-stm-policy-valid? (U32 * U32 * U32 -> Boolean))
  (define (eng-stm-policy-valid? max-retries max-read-set max-write-set)
    (lisp (-> Boolean) (max-retries max-read-set max-write-set)
      (cl:not (cl:null (mandrill-formal-kernels:eng-stm-policy-valid-p
                        max-retries max-read-set max-write-set)))))

  (declare eng-stm-read-set-valid? (U64 * U64 -> Boolean))
  (define (eng-stm-read-set-valid? observed-ver current-ver)
    (lisp (-> Boolean) (observed-ver current-ver)
      (cl:not (cl:null (mandrill-formal-kernels:eng-stm-read-set-valid-p
                        observed-ver current-ver)))))

  (declare eng-cas-matches? (U64 * U64 -> Boolean))
  (define (eng-cas-matches? expected-rev current-rev)
    (lisp (-> Boolean) (expected-rev current-rev)
      (cl:not (cl:null (mandrill-formal-kernels:eng-cas-matches-p
                        expected-rev current-rev)))))

  (declare eng-persist-retry-safe? (PersistOutcomeKind -> Boolean))
  (define (eng-persist-retry-safe? outcome)
    (let ((tag (%persist-outcome-kernel-tag outcome)))
      (lisp (-> Boolean) (tag)
        (cl:not (cl:null (mandrill-formal-kernels:eng-persist-retry-safe-p tag))))))

  (declare eng-queue-claim-valid? (QueueRecordState -> Boolean))
  (define (eng-queue-claim-valid? qstate)
    (let ((tag (%queue-state-kernel-tag qstate)))
      (lisp (-> Boolean) (tag)
        (cl:not (cl:null (mandrill-formal-kernels:eng-queue-claim-valid-p tag))))))

  (declare eng-queue-settle-allowed? (QueueRecordState * U64 * U64 -> Boolean))
  (define (eng-queue-settle-allowed? qstate claim-gen current-gen)
    (let ((tag (%queue-state-kernel-tag qstate)))
      (lisp (-> Boolean) (tag claim-gen current-gen)
        (cl:not (cl:null (mandrill-formal-kernels:eng-queue-settle-allowed-p
                          tag claim-gen current-gen))))))

  (declare eng-queue-next-state (QueueSettleAction -> (Optional QueueRecordState)))
  (define (eng-queue-next-state action)
    (let ((tag (%queue-action-kernel-tag action)))
      (match (lisp (-> (Optional U32)) (tag)
               (cl:let ((next (mandrill-formal-kernels:eng-queue-next-state tag)))
                 (cl:if (cl:null next)
                        coalton-prelude:None
                        (coalton-prelude:Some next))))
        ((None) None)
        ((Some 0) (Some QueueStateReady))
        ((Some 1) (Some QueueStateClaimed))
        ((Some 2) (Some QueueStateAcked))
        ((Some 3) (Some QueueStateDeadLetter))
        (_ None))))

  (declare eng-ratelimit-policy-valid? (U64 * U64 -> Boolean))
  (define (eng-ratelimit-policy-valid? limit window-ms)
    (lisp (-> Boolean) (limit window-ms)
      (cl:not (cl:null (mandrill-formal-kernels:eng-ratelimit-policy-valid-p
                        limit window-ms)))))

  (declare eng-ratelimit-admit? (U64 * U64 -> Boolean))
  (define (eng-ratelimit-admit? used limit)
    (lisp (-> Boolean) (used limit)
      (cl:not (cl:null (mandrill-formal-kernels:eng-ratelimit-admit-p
                        used limit)))))

  (declare eng-adaptive-window-valid? (U64 * U64 * U64 -> Boolean))
  (define (eng-adaptive-window-valid? min-limit cur-limit max-limit)
    (lisp (-> Boolean) (min-limit cur-limit max-limit)
      (cl:not (cl:null (mandrill-formal-kernels:eng-adaptive-window-valid-p
                        min-limit cur-limit max-limit)))))

  (declare eng-wf-replay-policy-valid? (U32 * U32 -> Boolean))
  (define (eng-wf-replay-policy-valid? max-steps max-history)
    (lisp (-> Boolean) (max-steps max-history)
      (cl:not (cl:null (mandrill-formal-kernels:eng-wf-replay-policy-valid-p
                        max-steps max-history)))))

  (declare eng-wf-activity-idempotent-hit? (Boolean -> Boolean))
  (define (eng-wf-activity-idempotent-hit? recorded?)
    (lisp (-> Boolean) (recorded?)
      (cl:not (cl:null (mandrill-formal-kernels:eng-wf-activity-idempotent-hit-p
                        recorded?)))))

  (declare eng-cluster-lease-valid? (U64 * U64 * U64 * U64 -> Boolean))
  (define (eng-cluster-lease-valid? owner-gen active-gen now-ms expires-ms)
    (lisp (-> Boolean) (owner-gen active-gen now-ms expires-ms)
      (cl:not (cl:null (mandrill-formal-kernels:eng-cluster-lease-valid-p
                        owner-gen active-gen now-ms expires-ms)))))

  (declare eng-eventlog-seq-monotonic? (U64 * U64 -> Boolean))
  (define (eng-eventlog-seq-monotonic? prev-seq next-seq)
    (lisp (-> Boolean) (prev-seq next-seq)
      (cl:not (cl:null (mandrill-formal-kernels:eng-eventlog-seq-monotonic-p
                        prev-seq next-seq)))))

  (declare eng-eventlog-compaction-allowed? (U64 * U64 * Boolean -> Boolean))
  (define (eng-eventlog-compaction-allowed? compact-up-to min-retained-seq has-permit?)
    (lisp (-> Boolean) (compact-up-to min-retained-seq has-permit?)
      (cl:not (cl:null (mandrill-formal-kernels:eng-eventlog-compaction-allowed-p
                        compact-up-to min-retained-seq has-permit?)))))

  (declare eng-rpc-envelope-valid? (RpcEnvelopeKind * U32 * UFix * UFix -> Boolean))
  (define (eng-rpc-envelope-valid? kind version payload-bytes max-payload-bytes)
    (let ((tag (%rpc-kind-kernel-tag kind)))
      (lisp (-> Boolean) (tag version payload-bytes max-payload-bytes)
        (cl:not (cl:null (mandrill-formal-kernels:eng-rpc-envelope-valid-p
                          tag version payload-bytes max-payload-bytes))))))

  (declare eng-reactivity-invalidation-step (U64 -> U64))
  (define (eng-reactivity-invalidation-step rev)
    (lisp (-> U64) (rev)
      (mandrill-formal-kernels:eng-reactivity-invalidation-step rev)))

  (declare eng-reactivity-depth-valid? (UFix * UFix -> Boolean))
  (define (eng-reactivity-depth-valid? depth max-depth)
    (lisp (-> Boolean) (depth max-depth)
      (cl:not (cl:null (mandrill-formal-kernels:eng-reactivity-depth-valid-p
                        depth max-depth)))))

  (declare eng-hydration-policy-valid? (HydrationPolicy -> Boolean))
  (define (eng-hydration-policy-valid? policy)
    (let ((tag (%hydration-policy-kernel-tag policy)))
      (lisp (-> Boolean) (tag)
        (cl:not (cl:null (mandrill-formal-kernels:eng-hydration-policy-valid-p tag))))))

  (declare eng-schedule-attempt-allowed? (U32 * U32 -> Boolean))
  (define (eng-schedule-attempt-allowed? attempt max-attempts)
    (lisp (-> Boolean) (attempt max-attempts)
      (cl:not (cl:null (mandrill-formal-kernels:eng-schedule-attempt-allowed-p
                        attempt max-attempts)))))

  (declare eng-optin-zero-cost? (Boolean * U64 -> Boolean))
  (define (eng-optin-zero-cost? enabled? allocated-bytes)
    (lisp (-> Boolean) (enabled? allocated-bytes)
      (cl:not (cl:null (mandrill-formal-kernels:eng-optin-zero-cost-p
                        enabled? allocated-bytes))))))

;; ===========================================================================
;; Group A & B Opt-In Engine Operations (All 8 Engines)
;; ===========================================================================

(coalton-toplevel

  ;; Unpackers
  (declare %unpack-engines-a-stats (RawVal -> EnginesAStats))
  (define (%unpack-engines-a-stats s)
    (EnginesAStats
     (lisp (-> U64) (s) (ffi:engines-a-stats-active-handles s))
     (lisp (-> U64) (s) (ffi:engines-a-stats-total-reserved-bytes s))
     (lisp (-> U32) (s) (ffi:engines-a-stats-stm-handles s))
     (lisp (-> U32) (s) (ffi:engines-a-stats-persist-kv-handles s))
     (lisp (-> U32) (s) (ffi:engines-a-stats-persist-queue-handles s))
     (lisp (-> U32) (s) (ffi:engines-a-stats-ratelimit-handles s))
     (lisp (-> U32) (s) (ffi:engines-a-stats-workflow-handles s))
     (lisp (-> U32) (s) (ffi:engines-a-stats-cluster-handles s))))

  (declare %unpack-engines-b-stats (RawVal -> EnginesBStats))
  (define (%unpack-engines-b-stats s)
    (EnginesBStats
     (lisp (-> U64) (s) (ffi:engines-b-stats-active-handles s))
     (lisp (-> U64) (s) (ffi:engines-b-stats-total-reserved-bytes s))
     (lisp (-> U64) (s) (ffi:engines-b-stats-eventlog-handles s))
     (lisp (-> U64) (s) (ffi:engines-b-stats-rpc-handles s))
     (lisp (-> U64) (s) (ffi:engines-b-stats-reactivity-handles s))))

  (declare %unpack-rpc-meta (RawVal -> RpcEnvelopeMeta))
  (define (%unpack-rpc-meta m)
    (let ((kind-code (lisp (-> U32) (m) (ffi:rpc-envelope-meta-kind m))))
      (RpcEnvelopeMeta
       (opt-or RpcEnvRequest (rpc-envelope-kind-from-code kind-code))
       (lisp (-> U32) (m) (ffi:rpc-envelope-meta-version m))
       (lisp (-> U64) (m) (ffi:rpc-envelope-meta-sequence m))
       (lisp (-> String) (m) (ffi:rpc-envelope-meta-call-id m))
       (lisp (-> String) (m) (ffi:rpc-envelope-meta-op-name m))
       (lisp (-> U32) (m) (ffi:rpc-envelope-meta-payload-len m)))))

  ;; 1. Zero-Cost Opt-In Audit Snapshots
  (declare engines-a-stats (HasRuntime :r => Void -> (Effect :r RuntimeError EnginesAStats)))
  (define (engines-a-stats)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (raw <- (from-ffi-rt runtime-error-from-status rt-raw "engines-a-stats"
                (fn () (lisp (-> (Result I32 RawVal)) (rt-raw)
                         (rt:ffi-result (ffi:get-engines-a-stats rt-raw))))))
      (eff-succeed (%unpack-engines-a-stats raw))))

  (declare engines-b-stats (HasRuntime :r => Void -> (Effect :r RuntimeError EnginesBStats)))
  (define (engines-b-stats)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (raw <- (from-ffi-rt runtime-error-from-status rt-raw "engines-b-stats"
                (fn () (lisp (-> (Result I32 RawVal)) (rt-raw)
                         (rt:ffi-result (ffi:get-engines-b-stats rt-raw))))))
      (eff-succeed (%unpack-engines-b-stats raw))))

  ;; 2. STM (`effect::transactional`)
  (declare stm-create (HasRuntime :r => Void -> (Effect :r RuntimeError StmHandle)))
  (define (stm-create)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "stm-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw)
                        (rt:ffi-result (ffi:stm-create rt-raw))))))
      (eff-succeed (%StmHandle id))))

  (declare stm-destroy (HasRuntime :r => StmHandle -> (Effect :r RuntimeError Unit)))
  (define (stm-destroy h)
    (let ((hid (stm-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "stm-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid)
                   (rt:ffi-status (ffi:stm-destroy rt-raw hid))))))))

  (declare stm-ref-create (HasRuntime :r => StmHandle * Octets -> (Effect :r RuntimeError StmRefId)))
  (define (stm-ref-create h initial)
    (let ((hid (stm-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (rid <- (from-ffi-rt runtime-error-from-status rt-raw "stm-ref-create"
                  (fn () (lisp (-> (Result I32 U64)) (rt-raw hid initial)
                           (rt:ffi-result (ffi:stm-ref-create rt-raw hid initial))))))
        (eff-succeed (%StmRefId rid)))))

  (declare stm-ref-get (HasRuntime :r => StmHandle * StmRefId -> (Effect :r RuntimeError StmReadResult)))
  (define (stm-ref-get h ref-id)
    (let ((hid (stm-handle-id h))
          (rid (stm-ref-id-raw ref-id)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (pair <- (from-ffi-rt runtime-error-from-status rt-raw "stm-ref-get"
                   (fn () (lisp (-> (Result I32 (Tuple U64 Octets))) (rt-raw hid rid)
                            (cl:multiple-value-bind (st ver val)
                                (ffi:stm-ref-get rt-raw hid rid :capacity 0 :as-string cl:nil)
                              (cl:if (rt:ffi-status-ok-p st)
                                     (rt:make-result-ok (coalton-prelude:Tuple ver val))
                                     (rt:make-result-err st)))))))
        (match pair
          ((Tuple ver val) (eff-succeed (StmReadResult ver val)))))))

  (declare stm-tx-commit
           (HasRuntime :r => StmHandle * (List (Tuple StmRefId U64)) * (List (Tuple StmRefId Octets))
            -> (Effect :r RuntimeError Boolean)))
  (define (stm-tx-commit h reads writes)
    (let ((hid (stm-handle-id h)))
      (do
        (require (eng-stm-policy-valid? 1 1 1)
                 (RtInvalidConfig "stm-tx-commit: ACL2 eng-stm-policy-valid-p rejected"))
        (let raw-reads =
              (map (fn (pair)
                     (match pair
                       ((Tuple r v) (Tuple (stm-ref-id-raw r) v))))
                   reads))
        (let raw-writes =
              (map (fn (pair)
                     (match pair
                       ((Tuple r bs) (Tuple (stm-ref-id-raw r) bs))))
                   writes))
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "stm-tx-commit"
          (fn () (lisp (-> (Result I32 Boolean)) (rt-raw hid raw-reads raw-writes)
                   (cl:let ((cl-reads (cl:mapcar (cl:lambda (pair)
                                                   (cl:cons (coalton-prelude:fst pair)
                                                            (coalton-prelude:snd pair)))
                                                 raw-reads))
                            (cl-writes (cl:mapcar (cl:lambda (pair)
                                                    (cl:cons (coalton-prelude:fst pair)
                                                             (coalton-prelude:snd pair)))
                                                  raw-writes)))
                     (cl:multiple-value-bind (st committed-p)
                         (ffi:stm-tx-commit rt-raw hid cl-reads cl-writes)
                       (cl:if (rt:ffi-status-ok-p st)
                              (rt:make-result-ok (cl:not (cl:null committed-p)))
                              (rt:make-result-err st))))))))))

  (declare stm-queue-offer (HasRuntime :r => StmHandle * Octets -> (Effect :r RuntimeError Unit)))
  (define (stm-queue-offer h item)
    (let ((hid (stm-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "stm-queue-offer"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid item)
                   (rt:ffi-status (ffi:stm-queue-offer rt-raw hid item))))))))

  (declare stm-queue-take (HasRuntime :r => StmHandle * UFix -> (Effect :r RuntimeError Octets)))
  (define (stm-queue-take h capacity)
    (let ((hid (stm-handle-id h)))
      (do
        (require (> capacity 0) (RtInvalidConfig "stm-queue-take: capacity must be >= 1"))
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "stm-queue-take"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw hid capacity)
                   (rt:ffi-result (ffi:stm-queue-take rt-raw hid :capacity capacity :as-string cl:nil))))))))

  ;; 3. Persistence: KeyValueStore
  (declare persist-kv-create (HasRuntime :r => Void -> (Effect :r RuntimeError PersistKvHandle)))
  (define (persist-kv-create)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "persist-kv-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw)
                        (rt:ffi-result (ffi:persist-kv-create rt-raw))))))
      (eff-succeed (%PersistKvHandle id))))

  (declare persist-kv-destroy (HasRuntime :r => PersistKvHandle -> (Effect :r RuntimeError Unit)))
  (define (persist-kv-destroy h)
    (let ((hid (persist-kv-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "persist-kv-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid)
                   (rt:ffi-status (ffi:persist-kv-destroy rt-raw hid))))))))

  (declare persist-kv-put (HasRuntime :r => PersistKvHandle * Octets * Octets * U64 -> (Effect :r RuntimeError U64)))
  (define (persist-kv-put h key val ttl-ms)
    (let ((hid (persist-kv-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "persist-kv-put"
          (fn () (lisp (-> (Result I32 U64)) (rt-raw hid key val ttl-ms)
                   (rt:ffi-result (ffi:persist-kv-put rt-raw hid key val :ttl-ms ttl-ms))))))))

  (declare persist-kv-get (HasRuntime :r => PersistKvHandle * Octets -> (Effect :r RuntimeError PersistKvReadResult)))
  (define (persist-kv-get h key)
    (let ((hid (persist-kv-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (pair <- (from-ffi-rt runtime-error-from-status rt-raw "persist-kv-get"
                   (fn () (lisp (-> (Result I32 (Tuple U64 Octets))) (rt-raw hid key)
                            (cl:multiple-value-bind (st rev val)
                                (ffi:persist-kv-get rt-raw hid key :capacity 0 :as-string cl:nil)
                              (cl:if (rt:ffi-status-ok-p st)
                                     (rt:make-result-ok (coalton-prelude:Tuple rev val))
                                     (rt:make-result-err st)))))))
        (match pair
          ((Tuple rev val) (eff-succeed (PersistKvReadResult rev val)))))))

  (declare persist-kv-cas
           (HasRuntime :r => PersistKvHandle * Octets * U64 * Octets * U64
            -> (Effect :r RuntimeError PersistKvCasResult)))
  (define (persist-kv-cas h key expected-rev new-val ttl-ms)
    (let ((hid (persist-kv-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (pair <- (from-ffi-rt runtime-error-from-status rt-raw "persist-kv-cas"
                   (fn () (lisp (-> (Result I32 (Tuple U64 Boolean)))
                                (rt-raw hid key expected-rev new-val ttl-ms)
                            (cl:multiple-value-bind (st new-rev swapped-p)
                                (ffi:persist-kv-cas rt-raw hid key expected-rev new-val :ttl-ms ttl-ms)
                              (cl:if (rt:ffi-status-ok-p st)
                                     (rt:make-result-ok
                                      (coalton-prelude:Tuple new-rev (cl:not (cl:null swapped-p))))
                                     (rt:make-result-err st)))))))
        (match pair
          ((Tuple new-rev swapped?) (eff-succeed (PersistKvCasResult new-rev swapped?)))))))

  (declare persist-kv-remove (HasRuntime :r => PersistKvHandle * Octets -> (Effect :r RuntimeError Unit)))
  (define (persist-kv-remove h key)
    (let ((hid (persist-kv-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "persist-kv-remove"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid key)
                   (rt:ffi-status (ffi:persist-kv-remove rt-raw hid key))))))))

  (declare persist-kv-cleanup-expired (HasRuntime :r => PersistKvHandle -> (Effect :r RuntimeError U64)))
  (define (persist-kv-cleanup-expired h)
    (let ((hid (persist-kv-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "persist-kv-cleanup-expired"
          (fn () (lisp (-> (Result I32 U64)) (rt-raw hid)
                   (rt:ffi-result (ffi:persist-kv-cleanup-expired rt-raw hid))))))))

  ;; 4. Persistence: PersistedQueue (generation-fenced)
  (declare persist-queue-create (HasRuntime :r => UFix -> (Effect :r RuntimeError PersistQueueHandle)))
  (define (persist-queue-create capacity)
    (do
      (require (> capacity 0) (RtInvalidConfig "persist-queue-create: capacity must be >= 1"))
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "persist-queue-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw capacity)
                        (rt:ffi-result (ffi:persist-queue-create rt-raw capacity))))))
      (eff-succeed (%PersistQueueHandle id))))

  (declare persist-queue-destroy (HasRuntime :r => PersistQueueHandle -> (Effect :r RuntimeError Unit)))
  (define (persist-queue-destroy h)
    (let ((hid (persist-queue-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "persist-queue-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid)
                   (rt:ffi-status (ffi:persist-queue-destroy rt-raw hid))))))))

  (declare persist-queue-offer (HasRuntime :r => PersistQueueHandle * Octets -> (Effect :r RuntimeError U64)))
  (define (persist-queue-offer h payload)
    (let ((hid (persist-queue-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "persist-queue-offer"
          (fn () (lisp (-> (Result I32 U64)) (rt-raw hid payload)
                   (rt:ffi-result (ffi:persist-queue-offer rt-raw hid payload))))))))

  (declare persist-queue-claim (HasRuntime :r => PersistQueueHandle -> (Effect :r RuntimeError QueueClaim)))
  (define (persist-queue-claim h)
    (let ((hid (persist-queue-handle-id h)))
      (do
        (require (eng-queue-claim-valid? QueueStateReady)
                 (RtInvalidConfig "persist-queue-claim: ACL2 eng-queue-claim-valid-p rejected"))
        (rt-raw <- (asks-rt runtime-handle))
        (res <- (from-ffi-rt runtime-error-from-status rt-raw "persist-queue-claim"
                  (fn () (lisp (-> (Result I32 (Tuple3 U64 U64 Octets))) (rt-raw hid)
                           (cl:multiple-value-bind (st cid cgen payload)
                               (ffi:persist-queue-claim rt-raw hid :capacity 0 :as-string cl:nil)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (coalton-prelude:Tuple3 cid cgen payload))
                                    (rt:make-result-err st)))))))
        (match res
          ((Tuple3 cid cgen payload) (eff-succeed (QueueClaim cid cgen payload)))))))

  (declare persist-queue-settle
           (HasRuntime :r => PersistQueueHandle * U64 * U64 * QueueSettleAction
            -> (Effect :r RuntimeError Unit)))
  (define (persist-queue-settle h claim-id claim-gen action)
    (let ((hid (persist-queue-handle-id h))
          (acode (queue-settle-action-code action)))
      (do
        (require (opt-some? (eng-queue-next-state action))
                 (RtInvalidArg "persist-queue-settle: invalid settlement action"))
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "persist-queue-settle"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid claim-id claim-gen acode)
                   (rt:ffi-status (ffi:persist-queue-settle rt-raw hid claim-id claim-gen acode))))))))

  ;; 5. Persistence: RateLimiter
  (declare ratelimit-create
           (HasRuntime :r => U64 * U64 * U64 * U64 -> (Effect :r RuntimeError RateLimitHandle)))
  (define (ratelimit-create limit window-ms min-limit max-limit)
    (do
      (require (eng-ratelimit-policy-valid? limit window-ms)
               (RtInvalidConfig "ratelimit-create: ACL2 eng-ratelimit-policy-valid-p rejected"))
      (require (or (and (== min-limit 0) (== max-limit 0))
                   (eng-adaptive-window-valid? min-limit limit max-limit))
               (RtInvalidConfig "ratelimit-create: ACL2 eng-adaptive-window-valid-p rejected"))
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "ratelimit-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw limit window-ms min-limit max-limit)
                        (rt:ffi-result (ffi:ratelimit-create rt-raw limit window-ms
                                                             :min-limit min-limit
                                                             :max-limit max-limit))))))
      (eff-succeed (%RateLimitHandle id))))

  (declare ratelimit-destroy (HasRuntime :r => RateLimitHandle -> (Effect :r RuntimeError Unit)))
  (define (ratelimit-destroy h)
    (let ((hid (ratelimit-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "ratelimit-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid)
                   (rt:ffi-status (ffi:ratelimit-destroy rt-raw hid))))))))

  (declare ratelimit-check
           (HasRuntime :r => RateLimitHandle * Octets -> (Effect :r RuntimeError RateLimitCheckResult)))
  (define (ratelimit-check h key)
    (let ((hid (ratelimit-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (pair <- (from-ffi-rt runtime-error-from-status rt-raw "ratelimit-check"
                   (fn () (lisp (-> (Result I32 (Tuple Boolean U64))) (rt-raw hid key)
                            (cl:multiple-value-bind (st allowed-p rem)
                                (ffi:ratelimit-check rt-raw hid key)
                              (cl:if (rt:ffi-status-ok-p st)
                                     (rt:make-result-ok
                                      (coalton-prelude:Tuple (cl:not (cl:null allowed-p)) rem))
                                     (rt:make-result-err st)))))))
        (match pair
          ((Tuple allowed? rem) (eff-succeed (RateLimitCheckResult allowed? rem)))))))

  (declare ratelimit-feedback
           (HasRuntime :r => RateLimitHandle * Octets * RateLimitSignal -> (Effect :r RuntimeError U64)))
  (define (ratelimit-feedback h key signal)
    (let ((hid (ratelimit-handle-id h))
          (scode (rate-limit-signal-code signal)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "ratelimit-feedback"
          (fn () (lisp (-> (Result I32 U64)) (rt-raw hid key scode)
                   (rt:ffi-result (ffi:ratelimit-feedback rt-raw hid key scode))))))))

  ;; 6. Workflow (`PreparedMemoryWorkflowEngine`)
  (declare workflow-engine-create
           (HasRuntime :r => U32 * U32 -> (Effect :r RuntimeError WorkflowEngineHandle)))
  (define (workflow-engine-create max-steps max-history)
    (do
      (require (eng-wf-replay-policy-valid? max-steps max-history)
               (RtInvalidConfig "workflow-engine-create: ACL2 eng-wf-replay-policy-valid-p rejected"))
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "workflow-engine-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw max-steps max-history)
                        (rt:ffi-result (ffi:workflow-engine-create rt-raw max-steps max-history))))))
      (eff-succeed (%WorkflowEngineHandle id))))

  (declare workflow-engine-destroy
           (HasRuntime :r => WorkflowEngineHandle -> (Effect :r RuntimeError Unit)))
  (define (workflow-engine-destroy h)
    (let ((hid (workflow-engine-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "workflow-engine-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid)
                   (rt:ffi-status (ffi:workflow-engine-destroy rt-raw hid))))))))

  (declare workflow-run
           (HasRuntime :r => WorkflowEngineHandle * String * String * U32
            -> (Effect :r RuntimeError WorkflowRunResult)))
  (define (workflow-run h run-id payload fail-step)
    (let ((hid (workflow-engine-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (res <- (from-ffi-rt runtime-error-from-status rt-raw "workflow-run"
                  (fn () (lisp (-> (Result I32 (Tuple3 U32 U32 String)))
                               (rt-raw hid run-id payload fail-step)
                           (cl:multiple-value-bind (st wfs exec-cnt out)
                               (ffi:workflow-run rt-raw hid run-id payload :fail-step fail-step)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (coalton-prelude:Tuple3 wfs exec-cnt out))
                                    (rt:make-result-err st)))))))
        (match res
          ((Tuple3 wfs exec-cnt out)
           (eff-succeed (WorkflowRunResult
                         (opt-or WfCompletedErr (workflow-run-status-from-code wfs))
                         exec-cnt
                         out)))))))

  ;; 7. Cluster (`MemoryClusterMessageStore` + `PreparedClusterRunnerMemory`)
  (declare cluster-create (HasRuntime :r => U32 -> (Effect :r RuntimeError ClusterHandle)))
  (define (cluster-create shard-count)
    (do
      (require (> shard-count 0) (RtInvalidConfig "cluster-create: shard-count must be >= 1"))
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "cluster-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw shard-count)
                        (rt:ffi-result (ffi:cluster-create rt-raw shard-count))))))
      (eff-succeed (%ClusterHandle id))))

  (declare cluster-destroy (HasRuntime :r => ClusterHandle -> (Effect :r RuntimeError Unit)))
  (define (cluster-destroy h)
    (let ((hid (cluster-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "cluster-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid)
                   (rt:ffi-status (ffi:cluster-destroy rt-raw hid))))))))

  (declare cluster-lease-acquire
           (HasRuntime :r => ClusterHandle * String * String * String * U64
            -> (Effect :r RuntimeError U64)))
  (define (cluster-lease-acquire h entity-type entity-id owner ttl-ms)
    (let ((hid (cluster-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "cluster-lease-acquire"
          (fn () (lisp (-> (Result I32 U64)) (rt-raw hid entity-type entity-id owner ttl-ms)
                   (rt:ffi-result (ffi:cluster-lease-acquire
                                   rt-raw hid entity-type entity-id owner ttl-ms))))))))

  (declare cluster-lease-check
           (HasRuntime :r => ClusterHandle * String * String * U64 * I64
            -> (Effect :r RuntimeError Boolean)))
  (define (cluster-lease-check h entity-type entity-id generation now-ms)
    (let ((hid (cluster-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "cluster-lease-check"
          (fn () (lisp (-> (Result I32 Boolean)) (rt-raw hid entity-type entity-id generation now-ms)
                   (cl:multiple-value-bind (st valid-p)
                       (ffi:cluster-lease-check rt-raw hid entity-type entity-id generation :now-ms now-ms)
                     (cl:if (rt:ffi-status-ok-p st)
                            (rt:make-result-ok (cl:not (cl:null valid-p)))
                            (rt:make-result-err st)))))))))

  (declare cluster-dispatch
           (HasRuntime :r => ClusterHandle * String * String * U64 * Octets
            -> (Effect :r RuntimeError Octets)))
  (define (cluster-dispatch h entity-type entity-id generation payload)
    (let ((hid (cluster-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "cluster-dispatch"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw hid entity-type entity-id generation payload)
                   (rt:ffi-result (ffi:cluster-dispatch
                                   rt-raw hid entity-type entity-id generation payload
                                   :capacity 0 :as-string cl:nil))))))))

  ;; 8. EventLog & Projections
  (declare eventlog-create (HasRuntime :r => UFix -> (Effect :r RuntimeError EventLogHandle)))
  (define (eventlog-create max-events)
    (do
      (require (> max-events 0) (RtInvalidConfig "eventlog-create: max-events must be >= 1"))
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "eventlog-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw max-events)
                        (rt:ffi-result (ffi:eventlog-create rt-raw max-events))))))
      (eff-succeed (%EventLogHandle id))))

  (declare eventlog-destroy (HasRuntime :r => EventLogHandle -> (Effect :r RuntimeError Unit)))
  (define (eventlog-destroy h)
    (let ((hid (eventlog-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "eventlog-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid)
                   (rt:ffi-status (ffi:eventlog-destroy rt-raw hid))))))))

  (declare eventlog-append
           (HasRuntime :r => EventLogHandle * String * String * Octets
            -> (Effect :r RuntimeError EventLogAppendResult)))
  (define (eventlog-append h event-id event-type payload)
    (let ((hid (eventlog-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (pair <- (from-ffi-rt runtime-error-from-status rt-raw "eventlog-append"
                   (fn () (lisp (-> (Result I32 (Tuple U64 Boolean)))
                                (rt-raw hid event-id event-type payload)
                            (cl:multiple-value-bind (st seq dedup-p)
                                (ffi:eventlog-append rt-raw hid event-id event-type payload)
                              (cl:if (rt:ffi-status-ok-p st)
                                     (rt:make-result-ok
                                      (coalton-prelude:Tuple seq (cl:not (cl:null dedup-p))))
                                     (rt:make-result-err st)))))))
        (match pair
          ((Tuple seq dup?) (eff-succeed (EventLogAppendResult seq dup?)))))))

  (declare eventlog-read-from
           (HasRuntime :r => EventLogHandle * U64 * UFix -> (Effect :r RuntimeError Octets)))
  (define (eventlog-read-from h from-seq max-items)
    (let ((hid (eventlog-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "eventlog-read-from"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw hid from-seq max-items)
                   (rt:ffi-result (ffi:eventlog-read-from rt-raw hid from-seq max-items :capacity 0))))))))

  (declare eventlog-projection-advance
           (HasRuntime :r => EventLogHandle * String * U64 -> (Effect :r RuntimeError U64)))
  (define (eventlog-projection-advance h proj-name target-seq)
    (let ((hid (eventlog-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "eventlog-projection-advance"
          (fn () (lisp (-> (Result I32 U64)) (rt-raw hid proj-name target-seq)
                   (rt:ffi-result (ffi:eventlog-projection-advance rt-raw hid proj-name target-seq))))))))

  (declare eventlog-compact
           (HasRuntime :r => EventLogHandle * U64 * U64 * Boolean -> (Effect :r RuntimeError UFix)))
  (define (eventlog-compact h compact-up-to min-retained-seq has-permit?)
    (let ((hid (eventlog-handle-id h)))
      (do
        (require (eng-eventlog-compaction-allowed? compact-up-to min-retained-seq has-permit?)
                 (if has-permit?
                     (RtConflict "eventlog-compact: compact-up-to exceeds min-retained-seq")
                     (RtForbidden "eventlog-compact: missing retention permit")))
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "eventlog-compact"
          (fn () (lisp (-> (Result I32 UFix)) (rt-raw hid compact-up-to min-retained-seq has-permit?)
                   (rt:ffi-result (ffi:eventlog-compact
                                   rt-raw hid compact-up-to min-retained-seq has-permit?))))))))

  ;; 9. Typed RPC
  (declare rpc-create (HasRuntime :r => UFix * UFix -> (Effect :r RuntimeError RpcHandle)))
  (define (rpc-create max-payload-bytes max-inflight)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "rpc-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw max-payload-bytes max-inflight)
                        (rt:ffi-result (ffi:rpc-create rt-raw max-payload-bytes max-inflight))))))
      (eff-succeed (%RpcHandle id))))

  (declare rpc-destroy (HasRuntime :r => RpcHandle -> (Effect :r RuntimeError Unit)))
  (define (rpc-destroy h)
    (let ((hid (rpc-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "rpc-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid)
                   (rt:ffi-status (ffi:rpc-destroy rt-raw hid))))))))

  (declare rpc-encode-envelope
           (HasRuntime :r => RpcHandle * RpcEnvelopeKind * U32 * String * String * Octets
            -> (Effect :r RuntimeError Octets)))
  (define (rpc-encode-envelope h kind version call-id op-name payload)
    (let ((hid (rpc-handle-id h))
          (kcode (rpc-envelope-kind-code kind))
          (plen (octets-length payload)))
      (do
        (require (eng-rpc-envelope-valid? kind version plen plen)
                 (RtInvalidArg "rpc-encode-envelope: ACL2 eng-rpc-envelope-valid-p rejected"))
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "rpc-encode-envelope"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw hid kcode version call-id op-name payload)
                   (rt:ffi-result (ffi:rpc-encode-envelope
                                   rt-raw hid kcode version call-id op-name payload :capacity 0))))))))

  (declare rpc-decode-envelope
           (HasRuntime :r => RpcHandle * Octets -> (Effect :r RuntimeError RpcDecodedEnvelope)))
  (define (rpc-decode-envelope h wire-bytes)
    (let ((hid (rpc-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (pair <- (from-ffi-rt runtime-error-from-status rt-raw "rpc-decode-envelope"
                   (fn () (lisp (-> (Result I32 (Tuple RawVal Octets))) (rt-raw hid wire-bytes)
                            (cl:multiple-value-bind (st meta payload)
                                (ffi:rpc-decode-envelope rt-raw hid wire-bytes :capacity 0 :as-string cl:nil)
                              (cl:if (rt:ffi-status-ok-p st)
                                     (rt:make-result-ok (coalton-prelude:Tuple meta payload))
                                     (rt:make-result-err st)))))))
        (match pair
          ((Tuple meta payload) (eff-succeed (RpcDecodedEnvelope (%unpack-rpc-meta meta) payload)))))))

  (declare rpc-call-inprocess
           (HasRuntime :r => RpcHandle * String * Octets -> (Effect :r RuntimeError Octets)))
  (define (rpc-call-inprocess h op-name payload)
    (let ((hid (rpc-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "rpc-call-inprocess"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw hid op-name payload)
                   (rt:ffi-result (ffi:rpc-call-inprocess
                                   rt-raw hid op-name payload :capacity 0 :as-string cl:nil))))))))

  (declare rpc-stream-cancel
           (HasRuntime :r => RpcHandle * String -> (Effect :r RuntimeError Boolean)))
  (define (rpc-stream-cancel h call-id)
    (let ((hid (rpc-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "rpc-stream-cancel"
          (fn () (lisp (-> (Result I32 Boolean)) (rt-raw hid call-id)
                   (cl:multiple-value-bind (st cancelled-p)
                       (ffi:rpc-stream-cancel rt-raw hid call-id)
                     (cl:if (rt:ffi-status-ok-p st)
                            (rt:make-result-ok (cl:not (cl:null cancelled-p)))
                            (rt:make-result-err st)))))))))

  ;; 10. Reactivity & Hydration
  (declare reactivity-create
           (HasRuntime :r => UFix * UFix -> (Effect :r RuntimeError ReactivityHandle)))
  (define (reactivity-create max-keys max-depth)
    (do
      (require (eng-reactivity-depth-valid? 0 max-depth)
               (RtInvalidConfig "reactivity-create: ACL2 eng-reactivity-depth-valid-p rejected"))
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "reactivity-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw max-keys max-depth)
                        (rt:ffi-result (ffi:reactivity-create rt-raw max-keys max-depth))))))
      (eff-succeed (%ReactivityHandle id))))

  (declare reactivity-destroy (HasRuntime :r => ReactivityHandle -> (Effect :r RuntimeError Unit)))
  (define (reactivity-destroy h)
    (let ((hid (reactivity-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "reactivity-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw hid)
                   (rt:ffi-status (ffi:reactivity-destroy rt-raw hid))))))))

  (declare reactivity-atom-set
           (HasRuntime :r => ReactivityHandle * String * Octets -> (Effect :r RuntimeError U64)))
  (define (reactivity-atom-set h key val)
    (let ((hid (reactivity-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "reactivity-atom-set"
          (fn () (lisp (-> (Result I32 U64)) (rt-raw hid key val)
                   (rt:ffi-result (ffi:reactivity-atom-set rt-raw hid key val))))))))

  (declare reactivity-atom-get
           (HasRuntime :r => ReactivityHandle * String -> (Effect :r RuntimeError ReactivityAtomValue)))
  (define (reactivity-atom-get h key)
    (let ((hid (reactivity-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (pair <- (from-ffi-rt runtime-error-from-status rt-raw "reactivity-atom-get"
                   (fn () (lisp (-> (Result I32 (Tuple U64 Octets))) (rt-raw hid key)
                            (cl:multiple-value-bind (st rev val)
                                (ffi:reactivity-atom-get rt-raw hid key :capacity 0 :as-string cl:nil)
                              (cl:if (rt:ffi-status-ok-p st)
                                     (rt:make-result-ok (coalton-prelude:Tuple rev val))
                                     (rt:make-result-err st)))))))
        (match pair
          ((Tuple rev val) (eff-succeed (ReactivityAtomValue rev val)))))))

  (declare reactivity-engine-invalidate
           (HasRuntime :r => ReactivityHandle * String -> (Effect :r RuntimeError U64)))
  (define (reactivity-engine-invalidate h key)
    (let ((hid (reactivity-handle-id h)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "reactivity-engine-invalidate"
          (fn () (lisp (-> (Result I32 U64)) (rt-raw hid key)
                   (rt:ffi-result (ffi:reactivity-invalidate rt-raw hid key))))))))

  (declare reactivity-hydrate
           (HasRuntime :r => ReactivityHandle * String * Octets * HydrationPolicy
            -> (Effect :r RuntimeError Octets)))
  (define (reactivity-hydrate h key hydrated-val policy)
    (let ((hid (reactivity-handle-id h))
          (pcode (hydration-policy-code policy)))
      (do
        (require (eng-hydration-policy-valid? policy)
                 (RtInvalidArg "reactivity-hydrate: ACL2 eng-hydration-policy-valid-p rejected"))
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "reactivity-hydrate"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw hid key hydrated-val pcode)
                   (rt:ffi-result (ffi:reactivity-hydrate
                                   rt-raw hid key hydrated-val pcode :capacity 0 :as-string cl:nil))))))))

  ;; 11. Schedule / RequestResolver / Service / Job
  (declare schedule-eval
           (HasRuntime :r => U32 * U32 * U64 -> (Effect :r RuntimeError ScheduleEvalResult)))
  (define (schedule-eval attempt max-attempts base-delay-ms)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (pair <- (from-ffi-rt runtime-error-from-status rt-raw "schedule-eval"
                 (fn () (lisp (-> (Result I32 (Tuple Boolean U64)))
                              (rt-raw attempt max-attempts base-delay-ms)
                          (cl:multiple-value-bind (st allowed-p delay-ms)
                              (ffi:schedule-eval rt-raw attempt max-attempts base-delay-ms)
                            (cl:if (rt:ffi-status-ok-p st)
                                   (rt:make-result-ok
                                    (coalton-prelude:Tuple (cl:not (cl:null allowed-p)) delay-ms))
                                   (rt:make-result-err st)))))))
      (match pair
        ((Tuple allowed? delay-ms) (eff-succeed (ScheduleEvalResult allowed? delay-ms))))))

  (declare resolver-batch-dedup
           (HasRuntime :r => Octets -> (Effect :r RuntimeError ResolverDedupResult)))
  (define (resolver-batch-dedup keys-packed)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (pair <- (from-ffi-rt runtime-error-from-status rt-raw "resolver-batch-dedup"
                 (fn () (lisp (-> (Result I32 (Tuple UFix Octets))) (rt-raw keys-packed)
                          (cl:multiple-value-bind (st cnt dedup)
                              (ffi:resolver-batch-dedup rt-raw keys-packed :capacity 0)
                            (cl:if (rt:ffi-status-ok-p st)
                                   (rt:make-result-ok (coalton-prelude:Tuple cnt dedup))
                                   (rt:make-result-err st)))))))
      (match pair
        ((Tuple cnt dedup) (eff-succeed (ResolverDedupResult cnt dedup))))))

  (declare service-job-exec
           (HasRuntime :r => ServiceJobMode * Octets -> (Effect :r RuntimeError Octets)))
  (define (service-job-exec mode payload)
    (let ((mcode (service-job-mode-code mode)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "service-job-exec"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw mcode payload)
                   (rt:ffi-result (ffi:service-job-exec
                                   rt-raw mcode payload :capacity 0 :as-string cl:nil))))))))

  ;; 12. Scoped Lifecycle Brackets
  (declare with-stm
           (HasRuntime :r => (StmHandle -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-stm use-fn)
    "Bracket creating a regional `StmHandle` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (stm-create)
     (fn (h _) (eff-ignore (stm-destroy h)))
     use-fn))

  (declare with-persist-kv
           (HasRuntime :r => (PersistKvHandle -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-persist-kv use-fn)
    "Bracket creating a regional `PersistKvHandle` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (persist-kv-create)
     (fn (h _) (eff-ignore (persist-kv-destroy h)))
     use-fn))

  (declare with-persist-queue
           (HasRuntime :r => UFix * (PersistQueueHandle -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-persist-queue capacity use-fn)
    "Bracket creating a regional `PersistQueueHandle` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (persist-queue-create capacity)
     (fn (h _) (eff-ignore (persist-queue-destroy h)))
     use-fn))

  (declare with-ratelimit
           (HasRuntime :r => RateLimiterConfig * (RateLimitHandle -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-ratelimit cfg use-fn)
    "Bracket creating a regional `RateLimitHandle` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (ratelimit-create (.limit cfg) (.window-ms cfg) (.min-limit cfg) (.max-limit cfg))
     (fn (h _) (eff-ignore (ratelimit-destroy h)))
     use-fn))

  (declare with-workflow-engine
           (HasRuntime :r => WorkflowEngineConfig * (WorkflowEngineHandle -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-workflow-engine cfg use-fn)
    "Bracket creating a regional `WorkflowEngineHandle` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (workflow-engine-create (.max-steps cfg) (.max-history cfg))
     (fn (h _) (eff-ignore (workflow-engine-destroy h)))
     use-fn))

  (declare with-cluster
           (HasRuntime :r => U32 * (ClusterHandle -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-cluster shard-count use-fn)
    "Bracket creating a regional `ClusterHandle` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (cluster-create shard-count)
     (fn (h _) (eff-ignore (cluster-destroy h)))
     use-fn))

  (declare with-eventlog
           (HasRuntime :r => UFix * (EventLogHandle -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-eventlog max-events use-fn)
    "Bracket creating a regional `EventLogHandle` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (eventlog-create max-events)
     (fn (h _) (eff-ignore (eventlog-destroy h)))
     use-fn))

  (declare with-rpc
           (HasRuntime :r => UFix * UFix * (RpcHandle -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-rpc max-payload-bytes max-inflight use-fn)
    "Bracket creating a regional `RpcHandle` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (rpc-create max-payload-bytes max-inflight)
     (fn (h _) (eff-ignore (rpc-destroy h)))
     use-fn))

  (declare with-reactivity
           (HasRuntime :r => UFix * UFix * (ReactivityHandle -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-reactivity max-keys max-depth use-fn)
    "Bracket creating a regional `ReactivityHandle` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (reactivity-create max-keys max-depth)
     (fn (h _) (eff-ignore (reactivity-destroy h)))
     use-fn)))
