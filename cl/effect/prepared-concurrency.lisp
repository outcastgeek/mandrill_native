;;;; cl/effect/prepared-concurrency.lisp
;;;;
;;;; Phase R10 Coalton 0.2 APIs over Rust `crates/effect` regional `Prepared*`
;;;; concurrency & streaming primitives (`mandrill-ffi:effect-*-*`):
;;;; - `PreparedQueue`, `PreparedPubSub`, `PreparedCallbackPubSub`, `PreparedSubscription`
;;;; - `PreparedWatch`, `PreparedSemaphore`, `PreparedPermit`, `PreparedGate`, `PreparedPartSem`
;;;; - `PreparedDeferred`, `PreparedLatch`
;;;; - `PreparedAtomicRef`, `PreparedSyncRef`, `PreparedSubRef`
;;;; - Scoped `PreparedPool` / `PreparedPoolLease`, & `prepared-stream-rechunk-fold`.

(in-package #:effect)

;; Policy & Status Enums ------------------------------------------------------

(def-enum PreparedQueueShutdownMode (:prefix prepared-queue-shutdown-mode :code-type :u32
                                     :json cl:nil :sql cl:nil :html cl:nil)
  (QueueShutdownDrain   :drain   :code 0)
  (QueueShutdownDiscard :discard :code 1))

(def-enum PreparedPubSubOverflow (:prefix prepared-pubsub-overflow :code-type :u32
                                  :json cl:nil :sql cl:nil :html cl:nil)
  (PubSubBackpressure :backpressure :code 0)
  (PubSubDropNewest   :drop-newest  :code 1)
  (PubSubDropOldest   :drop-oldest  :code 2))

(def-enum PreparedPubSubShutdownMode (:prefix prepared-pubsub-shutdown-mode :code-type :u32
                                      :json cl:nil :sql cl:nil :html cl:nil)
  (PubSubShutdownDrain   :drain   :code 0)
  (PubSubShutdownDiscard :discard :code 1))

(def-enum CallbackPubSubOverflow (:prefix callback-pubsub-overflow :code-type :u32
                                  :json cl:nil :sql cl:nil :html cl:nil)
  (CallbackDropNewest :drop-newest :code 0)
  (CallbackDropOldest :drop-oldest :code 1))

(def-enum CallbackPubSubContention (:prefix callback-pubsub-contention :code-type :u32
                                    :json cl:nil :sql cl:nil :html cl:nil)
  (CallbackContentionDropNewest :drop-newest :code 0)
  (CallbackContentionReject     :reject      :code 1))

(def-enum CallbackPublishStatus (:prefix callback-publish-status :code-type :u32
                                 :json cl:nil :sql cl:nil :html cl:nil)
  (CallbackAccepted         :accepted          :code 0)
  (CallbackDroppedFull      :dropped-full      :code 1)
  (CallbackDroppedContended :dropped-contended :code 2)
  (CallbackClosed           :closed            :code 3))

;; Sealed Nominal Regional Resource Handles -----------------------------------

(def-id PreparedQueue          :u64 :sealed cl:t :raw prepared-queue-id           :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedPubSub         :u64 :sealed cl:t :raw prepared-pubsub-id          :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedCallbackPubSub :u64 :sealed cl:t :raw prepared-callback-pubsub-id :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedSubscription   :u64 :sealed cl:t :raw prepared-subscription-id    :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedWatch          :u64 :sealed cl:t :raw prepared-watch-id           :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedSemaphore      :u64 :sealed cl:t :raw prepared-semaphore-id       :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedPermit         :u64 :sealed cl:t :raw prepared-permit-id          :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedGate           :u64 :sealed cl:t :raw prepared-gate-id            :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedPartSem        :u64 :sealed cl:t :raw prepared-part-sem-id        :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedDeferred       :u64 :sealed cl:t :raw prepared-deferred-id        :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedLatch          :u64 :sealed cl:t :raw prepared-latch-id           :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedAtomicRef      :u64 :sealed cl:t :raw prepared-atomic-ref-id      :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedSyncRef        :u64 :sealed cl:t :raw prepared-sync-ref-id        :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedSubRef         :u64 :sealed cl:t :raw prepared-sub-ref-id         :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedPool           :u64 :sealed cl:t :raw prepared-pool-id            :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id PreparedPoolLease      :u64 :sealed cl:t :raw prepared-pool-lease-id      :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)

;; Typed Report Records & Outcomes --------------------------------------------

(def-record PubSubPublishReport (:eq cl:t :prefix pubsub-report)
  (:delivered :ufix)
  (:dropped   :ufix))

(def-record CallbackPublishReport (:eq cl:t :prefix cb-report)
  (:status    CallbackPublishStatus)
  (:delivered :ufix)
  (:dropped   :ufix))

(def-record PreparedPoolAcquire (:eq cl:t :prefix pool-acquire)
  (:lease PreparedPoolLease)
  (:token :u64))

;; Immutable Config Records for Scoped Lifecycle Brackets ---------------------

(def-record PreparedQueueConfig (:accessors cl:nil :builder prepared-queue-config)
  (:capacity  :ufix :default 16)
  (:producers :ufix :default 1)
  (:takers    :ufix :default 1))

(def-record PreparedPubSubConfig (:accessors cl:nil :builder prepared-pubsub-config)
  (:capacity       :ufix                  :default 16)
  (:overflow       PreparedPubSubOverflow :default PubSubDropOldest)
  (:replay         :ufix                  :default 0)
  (:retain-current :bool                  :default coalton:False)
  (:publishers     :ufix                  :default 1)
  (:subscribers    :ufix                  :default 1))

(def-record PreparedCallbackPubSubConfig (:accessors cl:nil :builder prepared-callback-pubsub-config)
  (:capacity    :ufix                    :default 16)
  (:overflow    CallbackPubSubOverflow   :default CallbackDropOldest)
  (:replay      :ufix                    :default 0)
  (:contention  CallbackPubSubContention :default CallbackContentionDropNewest)
  (:subscribers :ufix                    :default 1))

(def-record PreparedWatchConfig (:accessors cl:nil :builder prepared-watch-config)
  (:receivers :ufix  :default 2)
  (:versions  :ufix  :default 4)
  (:initial   Octets :default (octets-empty)))

(def-record PreparedSemaphoreConfig (:accessors cl:nil :builder prepared-semaphore-config)
  (:capacity :ufix :default 1)
  (:initial  :ufix :default 1)
  (:waiters  :ufix :default 1))

(def-record PreparedPartSemConfig (:accessors cl:nil :builder prepared-part-sem-config)
  (:cap-per-part     :ufix :default 1)
  (:partitions       :ufix :default 1)
  (:waiters-per-part :ufix :default 1))

(def-record PreparedSyncRefConfig (:accessors cl:nil :builder prepared-sync-ref-config)
  (:versions :ufix  :default 4)
  (:waiters  :ufix  :default 2)
  (:initial  Octets :default (octets-empty)))

(def-record PreparedSubRefConfig (:accessors cl:nil :builder prepared-sub-ref-config)
  (:capacity    :ufix                  :default 16)
  (:overflow    PreparedPubSubOverflow :default PubSubDropOldest)
  (:subscribers :ufix                  :default 1)
  (:initial     Octets                 :default (octets-empty)))

(def-record PreparedPoolConfig (:accessors cl:nil :builder prepared-pool-config)
  (:capacity    :ufix :default 4)
  (:idle-ttl-ms :u64  :default (effect:ms 1 m)))

(coalton-toplevel
  (derive Eq)
  (define-type PreparedSubEvent
    "Next item or lag/end notification from a regional `PreparedSubscription`."
    (PreparedSubItem Octets)
    (PreparedSubLagged UFix)
    PreparedSubEnd)

  (derive Eq)
  (define-type PreparedDeferredOutcome
    "Resolved outcome from a regional `PreparedDeferred`."
    (PreparedDeferredOk Octets)
    (PreparedDeferredFailed I32)))

;; Concise Local Contraction Macros for Repetitive Regional Handle Calls ------

(cl:macrolet
    ((def-id-status-op (fn-name handle-type id-fn ffi-fn)
       (cl:let ((ctx (cl:string-downcase (cl:symbol-name fn-name))))
         `(def-ffi-effect ,fn-name ((h ,handle-type) -> :unit)
            :cap HasRuntime :handle runtime-handle :status cl:t
            :err RuntimeError :err-fn runtime-error-from-status :ctx ,ctx
            :let-binds ((hid (,id-fn h)))
            :lisp (,ffi-fn rt-raw hid))))
     (def-id-bool-op (fn-name handle-type id-fn ffi-fn)
       (cl:let ((ctx (cl:string-downcase (cl:symbol-name fn-name))))
         `(def-ffi-effect ,fn-name ((h ,handle-type) -> :bool)
            :cap HasRuntime :handle runtime-handle
            :err RuntimeError :err-fn runtime-error-from-status :ctx ,ctx
            :let-binds ((hid (,id-fn h)))
            :lisp (,ffi-fn rt-raw hid))))
     (def-id-octets-read-op (fn-name handle-type id-fn ffi-fn)
       (cl:let ((ctx (cl:string-downcase (cl:symbol-name fn-name))))
         `(def-ffi-effect ,fn-name ((h ,handle-type) -> Octets)
            :cap HasRuntime :handle runtime-handle
            :err RuntimeError :err-fn runtime-error-from-status :ctx ,ctx
            :let-binds ((hid (,id-fn h)))
            :lisp (,ffi-fn rt-raw hid :capacity 0 :as-string cl:nil))))
     (def-id-octets-write-op (fn-name handle-type id-fn ffi-fn)
       (cl:let ((ctx (cl:string-downcase (cl:symbol-name fn-name))))
         `(def-ffi-effect ,fn-name ((h ,handle-type) (data Octets) -> :unit)
            :cap HasRuntime :handle runtime-handle :status cl:t
            :err RuntimeError :err-fn runtime-error-from-status :ctx ,ctx
            :let-binds ((hid (,id-fn h)))
            :lisp (,ffi-fn rt-raw hid data)))))

  ;; Destroy / close / simple read-write operations across all 14 primitives
  (def-id-status-op       prepared-queue-rearm             PreparedQueue          prepared-queue-id           ffi:effect-queue-rearm)
  (def-id-status-op       prepared-queue-destroy           PreparedQueue          prepared-queue-id           ffi:effect-queue-destroy)
  (def-id-status-op       prepared-subscription-close      PreparedSubscription   prepared-subscription-id    ffi:effect-pubsub-sub-close)
  (def-id-status-op       prepared-pubsub-destroy          PreparedPubSub         prepared-pubsub-id          ffi:effect-pubsub-destroy)
  (def-id-status-op       prepared-callback-pubsub-destroy PreparedCallbackPubSub prepared-callback-pubsub-id ffi:effect-callback-pubsub-destroy)
  (def-id-octets-write-op prepared-watch-publish           PreparedWatch          prepared-watch-id           ffi:effect-watch-publish)
  (def-id-octets-read-op  prepared-watch-borrow            PreparedWatch          prepared-watch-id           ffi:effect-watch-borrow)
  (def-id-status-op       prepared-watch-destroy           PreparedWatch          prepared-watch-id           ffi:effect-watch-destroy)
  (def-id-status-op       prepared-permit-release          PreparedPermit         prepared-permit-id          ffi:effect-semaphore-permit-release)
  (def-id-bool-op         prepared-semaphore-close         PreparedSemaphore      prepared-semaphore-id       ffi:effect-semaphore-close)
  (def-id-status-op       prepared-semaphore-destroy       PreparedSemaphore      prepared-semaphore-id       ffi:effect-semaphore-destroy)
  (def-id-bool-op         prepared-gate-close              PreparedGate           prepared-gate-id            ffi:effect-gate-close)
  (def-id-status-op       prepared-gate-destroy            PreparedGate           prepared-gate-id            ffi:effect-gate-destroy)
  (def-id-bool-op         prepared-part-sem-close          PreparedPartSem        prepared-part-sem-id        ffi:effect-part-sem-close)
  (def-id-status-op       prepared-part-sem-destroy        PreparedPartSem        prepared-part-sem-id        ffi:effect-part-sem-destroy)
  (def-id-status-op       prepared-deferred-destroy        PreparedDeferred       prepared-deferred-id        ffi:effect-deferred-destroy)
  (def-id-bool-op         prepared-latch-open              PreparedLatch          prepared-latch-id           ffi:effect-latch-open)
  (def-id-status-op       prepared-latch-reset             PreparedLatch          prepared-latch-id           ffi:effect-latch-reset)
  (def-id-status-op       prepared-latch-destroy           PreparedLatch          prepared-latch-id           ffi:effect-latch-destroy)
  (def-id-octets-read-op  prepared-atomic-ref-get          PreparedAtomicRef      prepared-atomic-ref-id      ffi:effect-atomic-ref-get)
  (def-id-octets-write-op prepared-atomic-ref-set          PreparedAtomicRef      prepared-atomic-ref-id      ffi:effect-atomic-ref-set)
  (def-id-status-op       prepared-atomic-ref-destroy      PreparedAtomicRef      prepared-atomic-ref-id      ffi:effect-atomic-ref-destroy)
  (def-id-octets-read-op  prepared-sync-ref-read           PreparedSyncRef        prepared-sync-ref-id        ffi:effect-sync-ref-read)
  (def-id-status-op       prepared-sync-ref-destroy        PreparedSyncRef        prepared-sync-ref-id        ffi:effect-sync-ref-destroy)
  (def-id-octets-read-op  prepared-sub-ref-read            PreparedSubRef         prepared-sub-ref-id         ffi:effect-sub-ref-read)
  (def-id-status-op       prepared-sub-ref-destroy         PreparedSubRef         prepared-sub-ref-id         ffi:effect-sub-ref-destroy)
  (def-id-status-op       prepared-pool-lease-release      PreparedPoolLease      prepared-pool-lease-id      ffi:effect-pool-lease-release)
  (def-id-status-op       prepared-pool-lease-discard      PreparedPoolLease      prepared-pool-lease-id      ffi:effect-pool-lease-discard)
  (def-id-status-op       prepared-pool-shutdown           PreparedPool           prepared-pool-id            ffi:effect-pool-shutdown)
  (def-id-status-op       prepared-pool-destroy            PreparedPool           prepared-pool-id            ffi:effect-pool-destroy))

(def-ffi-effect prepared-queue-size ((q PreparedQueue) -> :ufix)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-queue-size"
  :let-binds ((qid (prepared-queue-id q)))
  :lisp (ffi:effect-queue-size rt-raw qid))

(def-ffi-effect prepared-queue-offer ((q PreparedQueue) (data Octets) (timeout-ms :u64) -> :unit)
  :cap HasRuntime :handle runtime-handle :status cl:t
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-queue-offer"
  :let-binds ((qid (prepared-queue-id q)))
  :lisp (ffi:effect-queue-offer rt-raw qid data timeout-ms))

(def-ffi-effect prepared-queue-take ((q PreparedQueue) (timeout-ms :u64) -> Octets)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-queue-take"
  :let-binds ((qid (prepared-queue-id q)))
  :lisp (ffi:effect-queue-take rt-raw qid :timeout-ms timeout-ms :capacity 0 :as-string cl:nil))

(def-ffi-effect prepared-watch-changed ((w PreparedWatch) (timeout-ms :u64) -> :unit)
  :cap HasRuntime :handle runtime-handle :status cl:t
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-watch-changed"
  :let-binds ((wid (prepared-watch-id w)))
  :lisp (ffi:effect-watch-changed rt-raw wid timeout-ms))

(def-ffi-effect prepared-semaphore-available ((s PreparedSemaphore) -> :ufix)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-semaphore-available"
  :let-binds ((sid (prepared-semaphore-id s)))
  :lisp (ffi:effect-semaphore-available rt-raw sid))

(def-ffi-effect prepared-semaphore-add-permits ((s PreparedSemaphore) (count :ufix) -> :unit)
  :cap HasRuntime :handle runtime-handle :status cl:t
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-semaphore-add-permits"
  :let-binds ((sid (prepared-semaphore-id s)))
  :lisp (ffi:effect-semaphore-add-permits rt-raw sid count))

(def-ffi-effect prepared-part-sem-prune-idle ((ps PreparedPartSem) -> :ufix)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-part-sem-prune-idle"
  :let-binds ((pid (prepared-part-sem-id ps)))
  :lisp (ffi:effect-part-sem-prune-idle rt-raw pid))

(def-ffi-effect prepared-deferred-publish ((d PreparedDeferred) (status-code :i32) (data Octets) -> :unit)
  :cap HasRuntime :handle runtime-handle :status cl:t
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-deferred-publish"
  :let-binds ((did (prepared-deferred-id d)))
  :lisp (ffi:effect-deferred-publish rt-raw did status-code data))

(def-ffi-effect prepared-latch-wait ((l PreparedLatch) (timeout-ms :u64) -> :unit)
  :cap HasRuntime :handle runtime-handle :status cl:t
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-latch-wait"
  :let-binds ((lid (prepared-latch-id l)))
  :lisp (ffi:effect-latch-wait rt-raw lid timeout-ms))

(def-ffi-effect prepared-atomic-ref-swap ((r PreparedAtomicRef) (data Octets) -> Octets)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-atomic-ref-swap"
  :let-binds ((rid (prepared-atomic-ref-id r)))
  :lisp (ffi:effect-atomic-ref-swap rt-raw rid data :as-string cl:nil))

(def-ffi-effect prepared-sync-ref-update ((r PreparedSyncRef) (data Octets) (timeout-ms :u64) -> Octets)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-sync-ref-update"
  :let-binds ((rid (prepared-sync-ref-id r)))
  :lisp (ffi:effect-sync-ref-update rt-raw rid data :timeout-ms timeout-ms :as-string cl:nil))

(def-ffi-effect prepared-stream-rechunk-fold ((chunks (:list Octets)) (batch-size :ufix) -> Octets)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "prepared-stream-rechunk-fold"
  :validate ((require (> batch-size 0) (RtInvalidConfig "prepared-stream-rechunk-fold: batch-size must be >= 1")))
  :lisp (ffi:effect-stream-rechunk-and-fold rt-raw chunks batch-size :capacity 0 :as-string cl:nil))

;; Constructors & Multi-Value / Structured Operations -------------------------

(coalton-toplevel

  ;; 1. `PreparedQueue`
  (declare prepared-queue-create (HasRuntime :r => UFix * UFix * UFix -> (Effect :r RuntimeError PreparedQueue)))
  (define (prepared-queue-create capacity producers takers)
    "Create a regional `PreparedQueue<Vec<u8>>` (`capacity == 0` selects `Rendezvous`)."
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-queue-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw capacity producers takers)
                        (rt:ffi-result (ffi:effect-queue-create rt-raw capacity producers takers))))))
      (eff-succeed (%PreparedQueue id))))

  (declare prepared-queue-shutdown (HasRuntime :r => PreparedQueue * PreparedQueueShutdownMode -> (Effect :r RuntimeError Unit)))
  (define (prepared-queue-shutdown q mode)
    (let ((qid (prepared-queue-id q))
          (mc (prepared-queue-shutdown-mode-code mode)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "prepared-queue-shutdown"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw qid mc)
                   (rt:ffi-status (ffi:effect-queue-shutdown rt-raw qid mc))))))))

  ;; 2. `PreparedPubSub` & `PreparedCallbackPubSub`
  (declare prepared-pubsub-create
           (HasRuntime :r => UFix * PreparedPubSubOverflow * UFix * Boolean * UFix * UFix
            -> (Effect :r RuntimeError PreparedPubSub)))
  (define (prepared-pubsub-create capacity overflow replay-len retain-current? publishers subscribers)
    (let ((ov (prepared-pubsub-overflow-code overflow)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-pubsub-create"
                 (fn () (lisp (-> (Result I32 U64))
                              (rt-raw capacity ov replay-len retain-current? publishers subscribers)
                          (rt:ffi-result (ffi:effect-pubsub-create
                                          rt-raw capacity ov replay-len retain-current?
                                          publishers subscribers))))))
        (eff-succeed (%PreparedPubSub id)))))

  (declare prepared-pubsub-subscribe (HasRuntime :r => PreparedPubSub -> (Effect :r RuntimeError PreparedSubscription)))
  (define (prepared-pubsub-subscribe ps)
    (let ((pid (prepared-pubsub-id ps)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (sid <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-pubsub-subscribe"
                  (fn () (lisp (-> (Result I32 U64)) (rt-raw pid)
                           (rt:ffi-result (ffi:effect-pubsub-subscribe rt-raw pid))))))
        (eff-succeed (%PreparedSubscription sid)))))

  (declare prepared-pubsub-subscribe-current
           (HasRuntime :r => PreparedPubSub -> (Effect :r RuntimeError (Tuple PreparedSubscription Octets))))
  (define (prepared-pubsub-subscribe-current ps)
    "Atomically subscribe and read retained current bytes from `ps`."
    (let ((pid (prepared-pubsub-id ps)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-pubsub-subscribe-current"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw pid)
                           (cl:multiple-value-bind (st sub-id bytes)
                               (ffi:effect-pubsub-subscribe-current rt-raw pid :capacity 0 :as-string cl:nil)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:cons sub-id bytes))
                                    (rt:make-result-err st)))))))
        (eff-succeed (Tuple (%PreparedSubscription (lisp (-> U64) (raw) (cl:car raw)))
                            (lisp (-> Octets) (raw) (cl:cdr raw)))))))

  (declare prepared-pubsub-publish (HasRuntime :r => PreparedPubSub * Octets * U64 -> (Effect :r RuntimeError PubSubPublishReport)))
  (define (prepared-pubsub-publish ps data timeout-ms)
    (let ((pid (prepared-pubsub-id ps)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-pubsub-publish"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw pid data timeout-ms)
                           (cl:multiple-value-bind (st delivered dropped)
                               (ffi:effect-pubsub-publish rt-raw pid data timeout-ms)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:cons delivered dropped))
                                    (rt:make-result-err st)))))))
        (eff-succeed (PubSubPublishReport (lisp (-> UFix) (raw) (cl:car raw))
                                          (lisp (-> UFix) (raw) (cl:cdr raw)))))))

  (declare prepared-subscription-take (HasRuntime :r => PreparedSubscription * U64 -> (Effect :r RuntimeError PreparedSubEvent)))
  (define (prepared-subscription-take sub timeout-ms)
    "Take next `PreparedSubEvent` (`PreparedSubItem`, `PreparedSubLagged`, or `PreparedSubEnd`)."
    (let ((sid (prepared-subscription-id sub)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-subscription-take"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw sid timeout-ms)
                           (cl:multiple-value-bind (st kind lagged bytes)
                               (ffi:effect-pubsub-sub-take rt-raw sid :timeout-ms timeout-ms :capacity 0 :as-string cl:nil)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:list kind lagged bytes))
                                    (rt:make-result-err st)))))))
        (let kind = (lisp (-> U32) (raw) (cl:first raw)))
        (cond
          ((== kind 0) (eff-succeed (PreparedSubItem (lisp (-> Octets) (raw) (cl:third raw)))))
          ((== kind 1) (eff-succeed (PreparedSubLagged (lisp (-> UFix) (raw) (cl:second raw)))))
          (True        (eff-succeed PreparedSubEnd))))))

  (declare prepared-pubsub-shutdown (HasRuntime :r => PreparedPubSub * PreparedPubSubShutdownMode -> (Effect :r RuntimeError Boolean)))
  (define (prepared-pubsub-shutdown ps mode)
    (let ((pid (prepared-pubsub-id ps))
          (mc (prepared-pubsub-shutdown-mode-code mode)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "prepared-pubsub-shutdown"
          (fn () (lisp (-> (Result I32 Boolean)) (rt-raw pid mc)
                   (rt:ffi-result (ffi:effect-pubsub-shutdown rt-raw pid mc))))))))

  (declare prepared-callback-pubsub-create
           (HasRuntime :r => UFix * CallbackPubSubOverflow * UFix * CallbackPubSubContention * UFix
            -> (Effect :r RuntimeError PreparedCallbackPubSub)))
  (define (prepared-callback-pubsub-create capacity overflow replay-len contention subscribers)
    (let ((ov (callback-pubsub-overflow-code overflow))
          (ct (callback-pubsub-contention-code contention)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-callback-pubsub-create"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw capacity ov replay-len ct subscribers)
                          (rt:ffi-result (ffi:effect-callback-pubsub-create
                                          rt-raw capacity ov replay-len ct subscribers))))))
        (eff-succeed (%PreparedCallbackPubSub id)))))

  (declare prepared-callback-pubsub-try-publish
           (HasRuntime :r => PreparedCallbackPubSub * Octets -> (Effect :r RuntimeError CallbackPublishReport)))
  (define (prepared-callback-pubsub-try-publish hub data)
    (let ((hid (prepared-callback-pubsub-id hub)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-callback-pubsub-try-publish"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw hid data)
                           (cl:multiple-value-bind (st pub-code del drop)
                               (ffi:effect-callback-pubsub-try-publish rt-raw hid data)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:list pub-code del drop))
                                    (rt:make-result-err st)))))))
        (let code = (lisp (-> U32) (raw) (cl:first raw)))
        (let pst = (opt-or CallbackClosed (callback-publish-status-from-code code)))
        (eff-succeed (CallbackPublishReport pst
                                            (lisp (-> UFix) (raw) (cl:second raw))
                                            (lisp (-> UFix) (raw) (cl:third raw)))))))

  (declare prepared-callback-pubsub-subscribe
           (HasRuntime :r => PreparedCallbackPubSub -> (Effect :r RuntimeError PreparedSubscription)))
  (define (prepared-callback-pubsub-subscribe hub)
    (let ((hid (prepared-callback-pubsub-id hub)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (sid <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-callback-pubsub-subscribe"
                  (fn () (lisp (-> (Result I32 U64)) (rt-raw hid)
                           (rt:ffi-result (ffi:effect-callback-pubsub-subscribe rt-raw hid))))))
        (eff-succeed (%PreparedSubscription sid)))))

  ;; 3. `PreparedWatch`
  (declare prepared-watch-create (HasRuntime :r => UFix * UFix * Octets -> (Effect :r RuntimeError PreparedWatch)))
  (define (prepared-watch-create receivers versions initial)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-watch-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw receivers versions initial)
                        (rt:ffi-result (ffi:effect-watch-create rt-raw receivers versions initial))))))
      (eff-succeed (%PreparedWatch id))))

  ;; 4. `PreparedSemaphore`, `PreparedGate`, & `PreparedPartSem`
  (declare prepared-semaphore-create (HasRuntime :r => UFix * UFix * UFix -> (Effect :r RuntimeError PreparedSemaphore)))
  (define (prepared-semaphore-create capacity initial waiters)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-semaphore-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw capacity initial waiters)
                        (rt:ffi-result (ffi:effect-semaphore-create rt-raw capacity initial waiters))))))
      (eff-succeed (%PreparedSemaphore id))))

  (declare prepared-semaphore-try-acquire (HasRuntime :r => PreparedSemaphore * UFix -> (Effect :r RuntimeError (Optional PreparedPermit))))
  (define (prepared-semaphore-try-acquire sem count)
    (let ((sid (prepared-semaphore-id sem)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (pid <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-semaphore-try-acquire"
                  (fn () (lisp (-> (Result I32 U64)) (rt-raw sid count)
                           (rt:ffi-result (ffi:effect-semaphore-try-acquire rt-raw sid count))))))
        (eff-succeed (if (== pid 0) None (Some (%PreparedPermit pid)))))))

  (declare prepared-semaphore-acquire (HasRuntime :r => PreparedSemaphore * UFix * U64 -> (Effect :r RuntimeError PreparedPermit)))
  (define (prepared-semaphore-acquire sem count timeout-ms)
    (let ((sid (prepared-semaphore-id sem)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (pid <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-semaphore-acquire"
                  (fn () (lisp (-> (Result I32 U64)) (rt-raw sid count timeout-ms)
                           (rt:ffi-result (ffi:effect-semaphore-acquire rt-raw sid count timeout-ms))))))
        (eff-succeed (%PreparedPermit pid)))))

  (declare prepared-gate-create (HasRuntime :r => UFix -> (Effect :r RuntimeError PreparedGate)))
  (define (prepared-gate-create waiters)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-gate-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw waiters)
                        (rt:ffi-result (ffi:effect-gate-create rt-raw waiters))))))
      (eff-succeed (%PreparedGate id))))

  (declare prepared-gate-enter (HasRuntime :r => PreparedGate * U64 -> (Effect :r RuntimeError PreparedPermit)))
  (define (prepared-gate-enter gate timeout-ms)
    (let ((gid (prepared-gate-id gate)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (pid <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-gate-enter"
                  (fn () (lisp (-> (Result I32 U64)) (rt-raw gid timeout-ms)
                           (rt:ffi-result (ffi:effect-gate-enter rt-raw gid timeout-ms))))))
        (eff-succeed (%PreparedPermit pid)))))

  (declare prepared-part-sem-create (HasRuntime :r => UFix * UFix * UFix -> (Effect :r RuntimeError PreparedPartSem)))
  (define (prepared-part-sem-create cap-per-part partitions waiters-per-part)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-part-sem-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw cap-per-part partitions waiters-per-part)
                        (rt:ffi-result (ffi:effect-part-sem-create
                                        rt-raw cap-per-part partitions waiters-per-part))))))
      (eff-succeed (%PreparedPartSem id))))

  (declare prepared-part-sem-try-acquire (HasRuntime :r => PreparedPartSem * String * UFix -> (Effect :r RuntimeError (Optional PreparedPermit))))
  (define (prepared-part-sem-try-acquire ps key count)
    (let ((pid (prepared-part-sem-id ps)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (perm <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-part-sem-try-acquire"
                   (fn () (lisp (-> (Result I32 U64)) (rt-raw pid key count)
                            (rt:ffi-result (ffi:effect-part-sem-try-acquire rt-raw pid key count))))))
        (eff-succeed (if (== perm 0) None (Some (%PreparedPermit perm)))))))

  ;; 5. `PreparedDeferred` & `PreparedLatch`
  (declare prepared-deferred-create (HasRuntime :r => UFix -> (Effect :r RuntimeError PreparedDeferred)))
  (define (prepared-deferred-create listeners)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-deferred-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw listeners)
                        (rt:ffi-result (ffi:effect-deferred-create rt-raw listeners))))))
      (eff-succeed (%PreparedDeferred id))))

  (declare prepared-deferred-try-take
           (HasRuntime :r => PreparedDeferred -> (Effect :r RuntimeError (Optional PreparedDeferredOutcome))))
  (define (prepared-deferred-try-take d)
    (let ((did (prepared-deferred-id d)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-deferred-try-take"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw did)
                           (cl:multiple-value-bind (st ready-p exit-st bytes)
                               (ffi:effect-deferred-try-take rt-raw did :capacity 0 :as-string cl:nil)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:list ready-p exit-st bytes))
                                    (rt:make-result-err st)))))))
        (if (lisp (-> Boolean) (raw) (cl:not (cl:null (cl:first raw))))
            (let ((ex-st (lisp (-> I32) (raw) (cl:second raw))))
              (if (== ex-st 0)
                  (eff-succeed (Some (PreparedDeferredOk (lisp (-> Octets) (raw) (cl:third raw)))))
                  (eff-succeed (Some (PreparedDeferredFailed ex-st)))))
            (eff-succeed None)))))

  (declare prepared-deferred-wait
           (HasRuntime :r => PreparedDeferred * U64 -> (Effect :r RuntimeError PreparedDeferredOutcome)))
  (define (prepared-deferred-wait d timeout-ms)
    (let ((did (prepared-deferred-id d)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-deferred-wait"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw did timeout-ms)
                           (cl:multiple-value-bind (st exit-st bytes)
                               (ffi:effect-deferred-wait rt-raw did :timeout-ms timeout-ms :capacity 0 :as-string cl:nil)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:cons exit-st bytes))
                                    (rt:make-result-err st)))))))
        (let ex-st = (lisp (-> I32) (raw) (cl:car raw)))
        (if (== ex-st 0)
            (eff-succeed (PreparedDeferredOk (lisp (-> Octets) (raw) (cl:cdr raw))))
            (eff-succeed (PreparedDeferredFailed ex-st))))))

  (declare prepared-latch-create (HasRuntime :r => UFix -> (Effect :r RuntimeError PreparedLatch)))
  (define (prepared-latch-create capacity)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-latch-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw capacity)
                        (rt:ffi-result (ffi:effect-latch-create rt-raw capacity))))))
      (eff-succeed (%PreparedLatch id))))

  ;; 6. `PreparedAtomicRef`, `PreparedSyncRef`, & `PreparedSubRef`
  (declare prepared-atomic-ref-create (HasRuntime :r => Octets -> (Effect :r RuntimeError PreparedAtomicRef)))
  (define (prepared-atomic-ref-create initial)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-atomic-ref-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw initial)
                        (rt:ffi-result (ffi:effect-atomic-ref-create rt-raw initial))))))
      (eff-succeed (%PreparedAtomicRef id))))

  (declare prepared-sync-ref-create (HasRuntime :r => UFix * UFix * Octets -> (Effect :r RuntimeError PreparedSyncRef)))
  (define (prepared-sync-ref-create versions waiters initial)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-sync-ref-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw versions waiters initial)
                        (rt:ffi-result (ffi:effect-sync-ref-create rt-raw versions waiters initial))))))
      (eff-succeed (%PreparedSyncRef id))))

  (declare prepared-sub-ref-create
           (HasRuntime :r => UFix * PreparedPubSubOverflow * UFix * Octets -> (Effect :r RuntimeError PreparedSubRef)))
  (define (prepared-sub-ref-create capacity overflow subscribers initial)
    (let ((ov (prepared-pubsub-overflow-code overflow)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-sub-ref-create"
                 (fn () (lisp (-> (Result I32 U64)) (rt-raw capacity ov subscribers initial)
                          (rt:ffi-result (ffi:effect-sub-ref-create
                                          rt-raw capacity ov subscribers initial))))))
        (eff-succeed (%PreparedSubRef id)))))

  (declare prepared-sub-ref-set (HasRuntime :r => PreparedSubRef * Octets * U64 -> (Effect :r RuntimeError PubSubPublishReport)))
  (define (prepared-sub-ref-set sr data timeout-ms)
    (let ((srid (prepared-sub-ref-id sr)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-sub-ref-set"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw srid data timeout-ms)
                           (cl:multiple-value-bind (st delivered dropped)
                               (ffi:effect-sub-ref-set rt-raw srid data timeout-ms)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:cons delivered dropped))
                                    (rt:make-result-err st)))))))
        (eff-succeed (PubSubPublishReport (lisp (-> UFix) (raw) (cl:car raw))
                                          (lisp (-> UFix) (raw) (cl:cdr raw)))))))

  (declare prepared-sub-ref-subscribe
           (HasRuntime :r => PreparedSubRef -> (Effect :r RuntimeError (Tuple PreparedSubscription Octets))))
  (define (prepared-sub-ref-subscribe sr)
    (let ((srid (prepared-sub-ref-id sr)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-sub-ref-subscribe"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw srid)
                           (cl:multiple-value-bind (st sub-id bytes)
                               (ffi:effect-sub-ref-subscribe rt-raw srid :capacity 0 :as-string cl:nil)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:cons sub-id bytes))
                                    (rt:make-result-err st)))))))
        (eff-succeed (Tuple (%PreparedSubscription (lisp (-> U64) (raw) (cl:car raw)))
                            (lisp (-> Octets) (raw) (cl:cdr raw)))))))

  ;; 7. Scoped `PreparedPool`
  (declare prepared-pool-create (HasRuntime :r => UFix * U64 -> (Effect :r RuntimeError PreparedPool)))
  (define (prepared-pool-create capacity idle-ttl-ms)
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-pool-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw capacity idle-ttl-ms)
                        (rt:ffi-result (ffi:effect-pool-create rt-raw capacity idle-ttl-ms))))))
      (eff-succeed (%PreparedPool id))))

  (declare prepared-pool-acquire (HasRuntime :r => PreparedPool -> (Effect :r RuntimeError PreparedPoolAcquire)))
  (define (prepared-pool-acquire pool)
    (let ((pid (prepared-pool-id pool)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "prepared-pool-acquire"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw pid)
                           (cl:multiple-value-bind (st lease-id token)
                               (ffi:effect-pool-acquire rt-raw pid)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:cons lease-id token))
                                    (rt:make-result-err st)))))))
        (eff-succeed (PreparedPoolAcquire
                      (%PreparedPoolLease (lisp (-> U64) (raw) (cl:car raw)))
                      (lisp (-> U64) (raw) (cl:cdr raw)))))))

  ;; 8. Scoped Lifecycle Brackets
  (declare with-prepared-queue
           (HasRuntime :r => PreparedQueueConfig * (PreparedQueue -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-queue cfg use-fn)
    "Bracket creating a regional `PreparedQueue` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-queue-create (.capacity cfg) (.producers cfg) (.takers cfg))
     (fn (q _) (eff-ignore (prepared-queue-destroy q)))
     use-fn))

  (declare with-prepared-pubsub
           (HasRuntime :r => PreparedPubSubConfig * (PreparedPubSub -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-pubsub cfg use-fn)
    "Bracket creating a regional `PreparedPubSub` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-pubsub-create (.capacity cfg) (.overflow cfg) (.replay cfg)
                             (.retain-current cfg) (.publishers cfg) (.subscribers cfg))
     (fn (ps _) (eff-ignore (prepared-pubsub-destroy ps)))
     use-fn))

  (declare with-prepared-subscription
           (HasRuntime :r => PreparedPubSub * (PreparedSubscription -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-subscription ps use-fn)
    "Bracket subscribing to `ps` and closing the `PreparedSubscription` uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-pubsub-subscribe ps)
     (fn (sub _) (eff-ignore (prepared-subscription-close sub)))
     use-fn))

  (declare with-prepared-callback-pubsub
           (HasRuntime :r => PreparedCallbackPubSubConfig * (PreparedCallbackPubSub -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-callback-pubsub cfg use-fn)
    "Bracket creating a regional `PreparedCallbackPubSub` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-callback-pubsub-create (.capacity cfg) (.overflow cfg) (.replay cfg)
                                      (.contention cfg) (.subscribers cfg))
     (fn (hub _) (eff-ignore (prepared-callback-pubsub-destroy hub)))
     use-fn))

  (declare with-prepared-watch
           (HasRuntime :r => PreparedWatchConfig * (PreparedWatch -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-watch cfg use-fn)
    "Bracket creating a regional `PreparedWatch` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-watch-create (.receivers cfg) (.versions cfg) (.initial cfg))
     (fn (w _) (eff-ignore (prepared-watch-destroy w)))
     use-fn))

  (declare with-prepared-semaphore
           (HasRuntime :r => PreparedSemaphoreConfig * (PreparedSemaphore -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-semaphore cfg use-fn)
    "Bracket creating a regional `PreparedSemaphore` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-semaphore-create (.capacity cfg) (.initial cfg) (.waiters cfg))
     (fn (sem _) (eff-ignore (prepared-semaphore-destroy sem)))
     use-fn))

  (declare with-prepared-permit
           (HasRuntime :r => PreparedSemaphore * UFix * U64 * (PreparedPermit -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-permit sem count timeout-ms use-fn)
    "Bracket acquiring a `PreparedPermit` from `sem` and releasing it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-semaphore-acquire sem count timeout-ms)
     (fn (perm _) (eff-ignore (prepared-permit-release perm)))
     use-fn))

  (declare with-prepared-gate
           (HasRuntime :r => UFix * (PreparedGate -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-gate waiters use-fn)
    "Bracket creating a regional `PreparedGate` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-gate-create waiters)
     (fn (gate _) (eff-ignore (prepared-gate-destroy gate)))
     use-fn))

  (declare with-prepared-part-sem
           (HasRuntime :r => PreparedPartSemConfig * (PreparedPartSem -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-part-sem cfg use-fn)
    "Bracket creating a regional `PreparedPartSem` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-part-sem-create (.cap-per-part cfg) (.partitions cfg) (.waiters-per-part cfg))
     (fn (ps _) (eff-ignore (prepared-part-sem-destroy ps)))
     use-fn))

  (declare with-prepared-deferred
           (HasRuntime :r => UFix * (PreparedDeferred -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-deferred listeners use-fn)
    "Bracket creating a regional `PreparedDeferred` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-deferred-create listeners)
     (fn (d _) (eff-ignore (prepared-deferred-destroy d)))
     use-fn))

  (declare with-prepared-latch
           (HasRuntime :r => UFix * (PreparedLatch -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-latch capacity use-fn)
    "Bracket creating a regional `PreparedLatch` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-latch-create capacity)
     (fn (l _) (eff-ignore (prepared-latch-destroy l)))
     use-fn))

  (declare with-prepared-atomic-ref
           (HasRuntime :r => Octets * (PreparedAtomicRef -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-atomic-ref initial use-fn)
    "Bracket creating a regional `PreparedAtomicRef` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-atomic-ref-create initial)
     (fn (r _) (eff-ignore (prepared-atomic-ref-destroy r)))
     use-fn))

  (declare with-prepared-sync-ref
           (HasRuntime :r => PreparedSyncRefConfig * (PreparedSyncRef -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-sync-ref cfg use-fn)
    "Bracket creating a regional `PreparedSyncRef` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-sync-ref-create (.versions cfg) (.waiters cfg) (.initial cfg))
     (fn (r _) (eff-ignore (prepared-sync-ref-destroy r)))
     use-fn))

  (declare with-prepared-sub-ref
           (HasRuntime :r => PreparedSubRefConfig * (PreparedSubRef -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-sub-ref cfg use-fn)
    "Bracket creating a regional `PreparedSubRef` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-sub-ref-create (.capacity cfg) (.overflow cfg) (.subscribers cfg) (.initial cfg))
     (fn (sr _) (eff-ignore (prepared-sub-ref-destroy sr)))
     use-fn))

  (declare with-prepared-pool
           (HasRuntime :r => PreparedPoolConfig * (PreparedPool -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-pool cfg use-fn)
    "Bracket creating a regional `PreparedPool` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-pool-create (.capacity cfg) (.idle-ttl-ms cfg))
     (fn (pool _) (eff-ignore (prepared-pool-destroy pool)))
     use-fn))

  (declare with-prepared-pool-lease
           (HasRuntime :r => PreparedPool * (PreparedPoolAcquire -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError :a)))
  (define (with-prepared-pool-lease pool use-fn)
    "Bracket acquiring a `PreparedPoolAcquire` from `pool` and releasing its lease uninterruptibly on every `Exit`."
    (eff-bracket
     (prepared-pool-acquire pool)
     (fn (acq _) (eff-ignore (prepared-pool-lease-release (pool-acquire-lease acq))))
     use-fn)))
