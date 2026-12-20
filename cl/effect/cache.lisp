;;;; cl/effect/cache.lisp
;;;;
;;;; Rust regional TTL `RegionalCache` (keeping cached payloads off SBCL's GC heap),
;;;; scoped bounded `ResourcePool`, and batched deduplicating `RequestResolver`.

(in-package #:effect)

;; Rust Regional TTL Cache (`REGION_EVENT_RING`) ------------------------------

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

(coalton-toplevel

  (declare cache-configure (HasRuntime :r => UFix * UFix * UFix -> (Effect :r RuntimeError RegionalCache)))
  (define (cache-configure max-entries max-total-bytes max-value-bytes)
    "Configure explicit entry count and total byte budget (`max-value-bytes` may be `0` for Rust two-phase sizing)."
    (do
      (require (> max-entries 0)     (RtInvalidConfig "cache-configure: max-entries must be >= 1"))
      (require (> max-total-bytes 0) (RtInvalidConfig "cache-configure: max-total-bytes must be >= 1"))
      (rt-h <- (eff-asks runtime-handle))
      (let rt-raw = (runtime-handle-raw rt-h))
      (from-ffi-rt runtime-error-from-status rt-raw "cache-configure"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw max-entries max-total-bytes)
                 (rt:ffi-status (rt:ffi-cache-configure rt-raw max-entries max-total-bytes)))))
      (eff-succeed (RegionalCache rt-h max-value-bytes))))

  (declare cache-put (RegionalCache * Octets * Octets * Duration -> (Effect :r RuntimeError Unit)))
  (define (cache-put cache key val ttl)
    (let ((ttl-ms (duration-as-millis ttl))
          (rt-raw (runtime-handle-raw (.cache-rt cache))))
      (do
        (require (> ttl-ms 0) (RtInvalidArg "cache-put: ttl must be >= 1 millisecond"))
        (from-ffi-rt runtime-error-from-status rt-raw "cache-put"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw key val ttl-ms)
                   (rt:ffi-status (rt:ffi-cache-put rt-raw key val ttl-ms))))))))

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
    (do
      (hit <- (cache-get cache key))
      (match hit
        ((Some bytes) (eff-succeed bytes))
        ((None)
         (do
           (computed <- compute)
           (cache-put cache key computed ttl)
           (eff-succeed computed)))))))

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
