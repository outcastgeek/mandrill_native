;;;; cl/effect/cache.lisp
;;;;
;;;; Rust regional TTL `RegionalCache` (validated fail-closed through ACL2 Domain 17
;;;; `cache-config-valid-p`, with observation/stats/refresh/single-flight coalescing),
;;;; regional `WeakCache`, regional `DependencyCache`, scoped bounded `ResourcePool`,
;;;; and batched deduplicating `RequestResolver`.

(in-package #:effect)

;; Rust Regional TTL Cache (`effect::Cache`) ----------------------------------

(def-enum CacheObservation (:prefix cache-observation :code-type :u32
                            :json cl:nil :sql cl:nil :html cl:nil)
  (CacheRetained :retained :code 0)
  (CacheShared   :shared   :code 1)
  (CacheLoaded   :loaded   :code 2))

(def-record CacheStats (:eq cl:t :prefix cache-stats)
  (:entries     :ufix)
  (:total-bytes :ufix))

(coalton-toplevel
  (derive Eq)
  (define-type CacheComputeBegin
    "Outcome of `cache-get-or-compute-begin` single-flight admission."
    (CacheComputeHit Octets CacheObservation)
    (CacheComputeLeader U64)))

(def-record RegionalCache (:accessors cl:nil)
  (:cache-rt              RuntimeHandle)
  (:cache-max-value-bytes :ufix))

(cl:defmacro cache-config (cl:&key max-entries max-total-bytes (max-value-bytes 0))
  "Data-driven Clojure/Malli builder calling `cache-configure` (requires explicit `:max-entries` and `:max-total-bytes`; `:max-value-bytes` defaults to `0` for Rust two-phase sizing):
     (eff:cache-config :max-entries 64 :max-total-bytes cap :max-value-bytes val-cap)"
  (cl:unless (cl:and max-entries max-total-bytes)
    (cl:error "cache-config requires explicit :max-entries and :max-total-bytes (zero magic defaults)"))
  `(cache-configure ,max-entries ,max-total-bytes ,max-value-bytes))

(def-ffi-effect cache-get ((cache RegionalCache) (key Octets) -> (:opt Octets))
  :from-handle (cache .cache-rt)
  :err RuntimeError :err-fn runtime-error-from-status :ctx "cache-get"
  :not-found-none cl:t
  :lisp (rt:ffi-cache-get rt-raw key 0))

(def-ffi-effect cache-clear ((cache RegionalCache) -> :unit)
  :from-handle (cache .cache-rt)
  :err RuntimeError :err-fn runtime-error-from-status :ctx "cache-clear"
  :status cl:t
  :lisp (rt:ffi-cache-clear rt-raw))

(def-ffi-effect cache-contains? ((cache RegionalCache) (key Octets) -> :bool)
  :from-handle (cache .cache-rt)
  :err RuntimeError :err-fn runtime-error-from-status :ctx "cache-contains"
  :lisp (ffi:effect-cache-contains rt-raw key))

(coalton-toplevel

  (declare %validate-cache-bounds (UFix * UFix -> (Effect :r RuntimeError Unit)))
  (define (%validate-cache-bounds max-entries max-total-bytes)
    "Fail-closed validation through ACL2 Domain 17 guard-verified `cache-config-valid-p`
and `cache-reconfigure-step`."
    (require (lisp (-> Boolean) (max-entries max-total-bytes)
               (cl:and (cl:not (cl:null (mandrill-formal-kernels:cache-config-valid-p
                                         max-entries max-total-bytes)))
                       (cl:let ((init (mandrill-formal-kernels:make-cache-state
                                       max-entries max-total-bytes)))
                         (cl:and (cl:eq (cl:first init) :ok)
                                 (cl:eq (cl:first
                                         (mandrill-formal-kernels:cache-reconfigure-step
                                          (cl:second init) max-entries max-total-bytes 0))
                                        :ok)))))
             (RtInvalidConfig
              "cache-configure rejected by ACL2 cache-config-valid-p / cache-reconfigure-step: max-entries and max-total-bytes must be >= 1")))

  (declare %validate-cache-put (RegionalCache * Octets * Octets * U64 -> (Effect :r RuntimeError Unit)))
  (define (%validate-cache-put cache key val ttl-ms)
    "Fail-closed admission check through ACL2 Domain 17 `cache-put-step`."
    (let ((max-v (.cache-max-value-bytes cache)))
      (eff-from-result
       (match (lisp (-> (Result String Unit)) (max-v key val ttl-ms)
                (cl:let* ((val-len (cl:length val))
                          (cap-bytes (cl:if (cl:> max-v 0) max-v (cl:max val-len 1)))
                          (init (mandrill-formal-kernels:make-cache-state 1 cap-bytes)))
                  (cl:if (cl:not (cl:eq (cl:first init) :ok))
                         (rt:make-result-err "cache-put rejected by ACL2 make-cache-state")
                         (cl:let ((step (mandrill-formal-kernels:cache-put-step
                                         (cl:second init) key val-len 0 ttl-ms)))
                           (cl:if (cl:eq (cl:first step) :ok)
                                  (rt:make-result-ok rt:*coalton-unit*)
                                  (rt:make-result-err
                                   (cl:format cl:nil "cache-put rejected by ACL2 cache-put-step (~S)"
                                              (cl:second step))))))))
         ((Ok _)    (Ok Unit))
         ((Err msg) (Err (RtMemoryUnderbudget msg)))))))

  (declare cache-configure (HasRuntime :r => UFix * UFix * UFix -> (Effect :r RuntimeError RegionalCache)))
  (define (cache-configure max-entries max-total-bytes max-value-bytes)
    "Configure explicit entry count and total byte budget (`max-value-bytes` may be `0` for Rust two-phase sizing)."
    (do
      (%validate-cache-bounds max-entries max-total-bytes)
      (rt-h <- (eff-asks runtime-handle))
      (let rt-raw = (runtime-handle-raw rt-h))
      (from-ffi-rt runtime-error-from-status rt-raw "cache-configure"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw max-entries max-total-bytes)
                 (rt:ffi-status (rt:ffi-cache-configure rt-raw max-entries max-total-bytes)))))
      (eff-succeed (RegionalCache rt-h max-value-bytes))))

  (declare cache-configure-ex (HasRuntime :r => UFix * UFix * Duration * UFix * UFix -> (Effect :r RuntimeError RegionalCache)))
  (define (cache-configure-ex max-entries max-total-bytes default-ttl max-active max-value-bytes)
    "Configure regional `effect::Cache` with explicit entries, bytes, default TTL, and active-loader bounds."
    (let ((default-ttl-ms (duration-as-millis default-ttl)))
      (do
        (%validate-cache-bounds max-entries max-total-bytes)
        (require (> max-active 0) (RtInvalidConfig "cache-configure-ex: max-active must be >= 1"))
        (rt-h <- (eff-asks runtime-handle))
        (let rt-raw = (runtime-handle-raw rt-h))
        (from-ffi-rt runtime-error-from-status rt-raw "cache-configure-ex"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw max-entries max-total-bytes default-ttl-ms max-active)
                   (rt:ffi-status (rt:ffi-cache-configure-ex
                                   rt-raw max-entries max-total-bytes default-ttl-ms max-active)))))
        (eff-succeed (RegionalCache rt-h max-value-bytes)))))

  (declare cache-put (RegionalCache * Octets * Octets * Duration -> (Effect :r RuntimeError Unit)))
  (define (cache-put cache key val ttl)
    (let ((ttl-ms (duration-as-millis ttl))
          (rt-raw (runtime-handle-raw (.cache-rt cache))))
      (do
        (require (> ttl-ms 0) (RtInvalidArg "cache-put: ttl must be >= 1 millisecond"))
        (%validate-cache-put cache key val ttl-ms)
        (from-ffi-rt runtime-error-from-status rt-raw "cache-put"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw key val ttl-ms)
                   (rt:ffi-status (rt:ffi-cache-put rt-raw key val ttl-ms))))))))

  (declare cache-refresh (RegionalCache * Octets * Octets * Duration -> (Effect :r RuntimeError Unit)))
  (define (cache-refresh cache key val ttl)
    "Atomically refresh/replace a cache entry with updated bytes and TTL."
    (let ((ttl-ms (duration-as-millis ttl))
          (rt-raw (runtime-handle-raw (.cache-rt cache))))
      (do
        (require (> ttl-ms 0) (RtInvalidArg "cache-refresh: ttl must be >= 1 millisecond"))
        (%validate-cache-put cache key val ttl-ms)
        (from-ffi-rt runtime-error-from-status rt-raw "cache-refresh"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw key val ttl-ms)
                   (rt:ffi-status (ffi:effect-cache-refresh rt-raw key val ttl-ms))))))))

  (declare %decode-cache-observation (U32 -> CacheObservation))
  (define (%decode-cache-observation code)
    (match (cache-observation-from-code code)
      ((Some obs) obs)
      ((None)     CacheLoaded)))

  (declare cache-get-observed (RegionalCache * Octets -> (Effect :r RuntimeError (Optional (Tuple Octets CacheObservation)))))
  (define (cache-get-observed cache key)
    "Read a cached entry alongside its `CacheObservation` (`CacheRetained`, `CacheShared`, or `CacheLoaded`), returning `None` on miss."
    (let ((rt-raw (runtime-handle-raw (.cache-rt cache))))
      (do
        (opt-raw <- (from-ffi-rt-opt runtime-error-from-status rt-raw "cache-get-observed"
                      (fn () (lisp (-> (Result I32 RawVal)) (rt-raw key)
                               (cl:multiple-value-bind (st bytes obs)
                                   (ffi:effect-cache-get-observed rt-raw key :capacity 0 :as-string cl:nil)
                                 (cl:if (rt:ffi-status-ok-p st)
                                        (rt:make-result-ok (cl:cons bytes obs))
                                        (rt:make-result-err st)))))))
        (eff-succeed
         (map (fn (pair)
                (Tuple (lisp (-> Octets) (pair) (cl:car pair))
                       (%decode-cache-observation (lisp (-> U32) (pair) (cl:cdr pair)))))
              opt-raw)))))

  (declare cache-try-get (RegionalCache * Octets -> (Effect :r RuntimeError (Optional Octets))))
  (define (cache-try-get cache key)
    "Non-loading lookup via Rust `effect::Cache::try_get`, returning `(Some bytes)` on hit or `None` on miss."
    (let ((rt-raw (runtime-handle-raw (.cache-rt cache))))
      (do
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "cache-try-get"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw key)
                           (cl:multiple-value-bind (st found-p bytes)
                               (ffi:effect-cache-try-get rt-raw key :capacity 0 :as-string cl:nil)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:cons found-p bytes))
                                    (rt:make-result-err st)))))))
        (if (lisp (-> Boolean) (raw) (cl:not (cl:null (cl:car raw))))
            (eff-succeed (Some (lisp (-> Octets) (raw) (cl:cdr raw))))
            (eff-succeed None)))))

  (declare cache-stats (RegionalCache -> (Effect :r RuntimeError CacheStats)))
  (define (cache-stats cache)
    "Report exact live entry count and total byte accounting after purging expired entries."
    (let ((rt-raw (runtime-handle-raw (.cache-rt cache))))
      (do
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "cache-stats"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw)
                           (cl:multiple-value-bind (st entries total-bytes)
                               (ffi:effect-cache-stats rt-raw)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:cons entries total-bytes))
                                    (rt:make-result-err st)))))))
        (eff-succeed (CacheStats (lisp (-> UFix) (raw) (cl:car raw))
                                 (lisp (-> UFix) (raw) (cl:cdr raw)))))))

  (declare cache-get-or-compute-begin (RegionalCache * Octets -> (Effect :r RuntimeError CacheComputeBegin)))
  (define (cache-get-or-compute-begin cache key)
    "Begin single-flight coalesced lookup/compute (`CacheComputeHit` on retained/shared hit, `CacheComputeLeader token` on miss)."
    (let ((rt-raw (runtime-handle-raw (.cache-rt cache))))
      (do
        (raw <- (from-ffi-rt runtime-error-from-status rt-raw "cache-get-or-compute-begin"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw key)
                           (cl:multiple-value-bind (st bytes obs tok)
                               (ffi:effect-cache-get-or-compute-begin
                                rt-raw key :capacity 0 :as-string cl:nil)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:list bytes obs tok))
                                    (rt:make-result-err st)))))))
        (let tok = (lisp (-> U64) (raw) (cl:third raw)))
        (if (> tok 0)
            (eff-succeed (CacheComputeLeader tok))
            (eff-succeed (CacheComputeHit
                          (lisp (-> Octets) (raw) (cl:first raw))
                          (%decode-cache-observation (lisp (-> U32) (raw) (cl:second raw)))))))))

  (declare cache-get-or-compute-complete (RegionalCache * U64 * Octets * Duration * Boolean -> (Effect :r RuntimeError Unit)))
  (define (cache-get-or-compute-complete cache token val ttl failed?)
    "Complete or abort a single-flight compute token, waking all coalesced waiters."
    (let ((rt-raw (runtime-handle-raw (.cache-rt cache)))
          (ttl-ms (duration-as-millis ttl)))
      (from-ffi-rt runtime-error-from-status rt-raw "cache-get-or-compute-complete"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw token val ttl-ms failed?)
                 (rt:ffi-status (ffi:effect-cache-get-or-compute-complete
                                 rt-raw token val ttl-ms :failed failed?)))))))

  (declare cache-invalidate (RegionalCache * Octets -> (Effect :r RuntimeError Boolean)))
  (define (cache-invalidate cache key)
    "Invalidate `key` in Rust's regional TTL cache (`True` if removed, `False` if absent)."
    (let ((rt-raw (runtime-handle-raw (.cache-rt cache))))
      (eff-map opt-some?
               (from-ffi-rt-opt runtime-error-from-status rt-raw "cache-invalidate"
                 (fn () (lisp (-> (Result I32 Unit)) (rt-raw key)
                          (rt:ffi-status (rt:ffi-cache-invalidate rt-raw key))))))))

  (declare cache-get-or-compute (RegionalCache * Octets * Duration * (Effect :r RuntimeError Octets) -> (Effect :r RuntimeError Octets)))
  (define (cache-get-or-compute cache key ttl compute)
    "Single-flight coalesced read-through backed by Rust `effect::Cache` + `Deferred`."
    (let ((ttl-ms (duration-as-millis ttl)))
      (do
        (require (> ttl-ms 0) (RtInvalidArg "cache-get-or-compute: ttl must be >= 1 millisecond"))
        (begin-res <- (cache-get-or-compute-begin cache key))
        (match begin-res
          ((CacheComputeHit bytes _) (eff-succeed bytes))
          ((CacheComputeLeader token)
           (eff-on-exit
            compute
            (fn (ex)
              (match ex
                ((Succeeded computed)
                 (eff-ignore (cache-get-or-compute-complete cache token computed ttl False)))
                (_
                 (eff-ignore (cache-get-or-compute-complete cache token (octets-empty) ttl True))))))))))))

;; Regional `WeakCache` & `DependencyCache` -----------------------------------

(def-id WeakCache       :u64 :sealed cl:t :raw weak-cache-id :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(def-id DependencyCache :u64 :sealed cl:t :raw dep-cache-id  :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)

(coalton-toplevel

  (declare weak-cache-create (HasRuntime :r => UFix * UFix -> (Effect :r RuntimeError WeakCache)))
  (define (weak-cache-create associations active)
    "Create a regional `effect::WeakCache` backed by `PreparedWeakCacheStorage`."
    (do
      (require (> associations 0) (RtInvalidConfig "weak-cache-create: associations must be >= 1"))
      (require (> active 0)       (RtInvalidConfig "weak-cache-create: active must be >= 1"))
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "weak-cache-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw associations active)
                        (rt:ffi-result (ffi:effect-weak-cache-create rt-raw associations active))))))
      (eff-succeed (%WeakCache id))))

  (declare weak-cache-put-or-get (HasRuntime :r => WeakCache * String * Octets * Octets -> (Effect :r RuntimeError Octets)))
  (define (weak-cache-put-or-get wc partition key val)
    "Return existing weak-cached value in `partition` for `key`, or insert and return `val`."
    (let ((wid (weak-cache-id wc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "weak-cache-put-or-get"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw wid partition key val)
                   (rt:ffi-result (ffi:effect-weak-cache-put-or-get
                                   rt-raw wid partition key val :capacity 0 :as-string cl:nil))))))))

  (declare weak-cache-invalidate (HasRuntime :r => WeakCache * Octets -> (Effect :r RuntimeError Unit)))
  (define (weak-cache-invalidate wc key)
    (let ((wid (weak-cache-id wc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "weak-cache-invalidate"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw wid key)
                   (rt:ffi-status (ffi:effect-weak-cache-invalidate rt-raw wid key))))))))

  (declare weak-cache-destroy (HasRuntime :r => WeakCache -> (Effect :r RuntimeError Unit)))
  (define (weak-cache-destroy wc)
    (let ((wid (weak-cache-id wc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "weak-cache-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw wid)
                   (rt:ffi-status (ffi:effect-weak-cache-destroy rt-raw wid))))))))

  (declare with-weak-cache (HasRuntime :r => UFix * UFix * (WeakCache -> (Effect :r RuntimeError :a)) -> (Effect :r RuntimeError :a)))
  (define (with-weak-cache associations active use-fn)
    "Bracket creating a regional `WeakCache` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (weak-cache-create associations active)
     (fn (wc _) (eff-ignore (weak-cache-destroy wc)))
     use-fn))

  (declare dep-cache-create (HasRuntime :r => UFix * UFix * UFix -> (Effect :r RuntimeError DependencyCache)))
  (define (dep-cache-create max-entries max-active max-deps)
    "Create a regional `PreparedDependencyCache` backed by `PreparedDependencyStorage`."
    (do
      (require (> max-entries 0) (RtInvalidConfig "dep-cache-create: max-entries must be >= 1"))
      (require (> max-active 0)  (RtInvalidConfig "dep-cache-create: max-active must be >= 1"))
      (require (> max-deps 0)    (RtInvalidConfig "dep-cache-create: max-deps must be >= 1"))
      (rt-raw <- (asks-rt runtime-handle))
      (id <- (from-ffi-rt runtime-error-from-status rt-raw "dep-cache-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw max-entries max-active max-deps)
                        (rt:ffi-result (ffi:effect-dep-cache-create rt-raw max-entries max-active max-deps))))))
      (eff-succeed (%DependencyCache id))))

  (declare dep-cache-set (HasRuntime :r => DependencyCache * Octets * Octets * (List Octets) -> (Effect :r RuntimeError Unit)))
  (define (dep-cache-set dc key val deps)
    "Store `key -> val` associated with explicit dependency identities `deps`."
    (let ((did (dep-cache-id dc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "dep-cache-set"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw did key val deps)
                   (rt:ffi-status (ffi:effect-dep-cache-set rt-raw did key val deps))))))))

  (declare dep-cache-get (HasRuntime :r => DependencyCache * Octets -> (Effect :r RuntimeError (Optional Octets))))
  (define (dep-cache-get dc key)
    (let ((did (dep-cache-id dc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt-opt runtime-error-from-status rt-raw "dep-cache-get"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw did key)
                   (rt:ffi-result (ffi:effect-dep-cache-get rt-raw did key :capacity 0 :as-string cl:nil))))))))

  (declare dep-cache-invalidate-key (HasRuntime :r => DependencyCache * Octets -> (Effect :r RuntimeError Unit)))
  (define (dep-cache-invalidate-key dc key)
    (let ((did (dep-cache-id dc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "dep-cache-invalidate-key"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw did key)
                   (rt:ffi-status (ffi:effect-dep-cache-invalidate-key rt-raw did key))))))))

  (declare dep-cache-invalidate-dep (HasRuntime :r => DependencyCache * Octets -> (Effect :r RuntimeError Unit)))
  (define (dep-cache-invalidate-dep dc dep)
    (let ((did (dep-cache-id dc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "dep-cache-invalidate-dep"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw did dep)
                   (rt:ffi-status (ffi:effect-dep-cache-invalidate-dep rt-raw did dep))))))))

  (declare dep-cache-clear (HasRuntime :r => DependencyCache -> (Effect :r RuntimeError Unit)))
  (define (dep-cache-clear dc)
    (let ((did (dep-cache-id dc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "dep-cache-clear"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw did)
                   (rt:ffi-status (ffi:effect-dep-cache-clear rt-raw did))))))))

  (declare dep-cache-destroy (HasRuntime :r => DependencyCache -> (Effect :r RuntimeError Unit)))
  (define (dep-cache-destroy dc)
    (let ((did (dep-cache-id dc)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "dep-cache-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw did)
                   (rt:ffi-status (ffi:effect-dep-cache-destroy rt-raw did))))))))

  (declare with-dep-cache (HasRuntime :r => UFix * UFix * UFix * (DependencyCache -> (Effect :r RuntimeError :a)) -> (Effect :r RuntimeError :a)))
  (define (with-dep-cache max-entries max-active max-deps use-fn)
    "Bracket creating a regional `DependencyCache` and destroying it uninterruptibly on every `Exit`."
    (eff-bracket
     (dep-cache-create max-entries max-active max-deps)
     (fn (dc _) (eff-ignore (dep-cache-destroy dc)))
     use-fn)))

;; Bounded Scoped `ResourcePool :r :e :a` -------------------------------------

(def-record (ResourcePool :r :e :a) (:accessors cl:nil)
  (:pool-sem     Semaphore)
  (:pool-idle    (Queue :a))
  (:pool-created (Ref (:list :a)))
  (:pool-acquire (Effect :r :e :a)))

(coalton-toplevel

  (define (%release-all-pooled items release-fn)
    (match items
      ((Nil)            (eff-unit))
      ((Cons item rest) (eff-ensuring (release-fn item) (%release-all-pooled rest release-fn)))))

  (declare pool-make (Scope * UFix * (Effect :r :e :a) * (:a -> (Effect :r :e-rel Unit)) -> (Effect :r :e (ResourcePool :r :e :a))))
  (define (pool-make sc max-size acquire-fn release-fn)
    "Create a bounded `ResourcePool` tied to `sc`; all created items release LIFO on scope close."
    (if (== max-size 0)
        (eff-die "pool-make: max-size must be >= 1")
        (do
          (sem         <- (semaphore-make max-size))
          (idle        <- (queue-bounded max-size))
          (created-ref <- (ref-make Nil))
          (scope-add-finalizer
           sc
           (do
             (queue-shutdown idle)
             (items <- (ref-modify created-ref (fn (xs) (Tuple xs Nil))))
             (%release-all-pooled items release-fn)))
          (eff-succeed (ResourcePool sem idle created-ref acquire-fn)))))

  (declare pool-available ((ResourcePool :r :e :a) -> (Effect :r :e2 UFix)))
  (define (pool-available pool) (semaphore-available (.pool-sem pool)))

  (declare pool-with-resource ((ResourcePool :r :e :a) * (:a -> (Effect :r :e :b)) -> (Effect :r :e :b)))
  (define (pool-with-resource pool use)
    "Borrow a pooled resource (reusing idle or acquiring up to `max-size`) and return it uninterruptibly."
    (semaphore-with-permits
     (.pool-sem pool)
     1
     (eff-bracket
      (do
        (opt <- (queue-try-take (.pool-idle pool)))
        (match opt
          ((Some existing) (eff-succeed existing))
          ((None)
           (do
             (fresh <- (.pool-acquire pool))
             (ref-update (.pool-created pool) (fn (xs) (Cons fresh xs)))
             (eff-succeed fresh)))))
      (fn (res _exit) (eff-void (queue-try-offer (.pool-idle pool) res)))
      use)))

  ;; Batched Deduplicating `RequestResolver :r :e :req :res` ------------------

  (define-type (RequestResolver :r :e :req :res)
    (%RequestResolver ((List :req) -> (Effect :r :e (List (Tuple :req :res))))))
  (declare resolver-make (((List :req) -> (Effect :r :e (List (Tuple :req :res)))) -> (RequestResolver :r :e :req :res)))
  (define (resolver-make batch-fn) (%RequestResolver batch-fn))
  (define (%resolver-batch-fn r)   (match r ((%RequestResolver f) f)))

  (define (%list-contains? x xs)
    (match xs
      ((Nil)      False)
      ((Cons h t) (if (== x h) True (%list-contains? x t)))))

  (define (%dedup-preserve-order items seen)
    (match items
      ((Nil)      (reverse seen))
      ((Cons h t) (if (%list-contains? h seen)
                      (%dedup-preserve-order t seen)
                      (%dedup-preserve-order t (Cons h seen))))))

  (define (%assoc-lookup key pairs)
    (match pairs
      ((Nil) None)
      ((Cons (Tuple k v) rest) (if (== k key) (Some v) (%assoc-lookup key rest)))))

  (declare resolver-execute-batch (Eq :req => (RequestResolver :r :e :req :res) * (List :req) -> (Effect :r :e (List (Optional :res)))))
  (define (resolver-execute-batch resolver reqs)
    "Deduplicate `reqs`, call the batch loader once on unique keys, and align results to input order."
    (match reqs
      ((Nil) (eff-succeed Nil))
      (_
       (eff-map (fn (pairs) (map (fn (req) (%assoc-lookup req pairs)) reqs))
                ((%resolver-batch-fn resolver) (%dedup-preserve-order reqs Nil))))))

  (declare resolver-execute (Eq :req => (RequestResolver :r :e :req :res) * :req -> (Effect :r :e (Optional :res))))
  (define (resolver-execute resolver req)
    (eff-map (fn (xs) (match xs ((Cons first _) first) ((Nil) None)))
             (resolver-execute-batch resolver (singleton req)))))
