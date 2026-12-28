;;;; cl/tests/effect-tests.lisp
;;;;
;;;; Comprehensive Phase 3 test suite for `cl/effect`:
;;;;   1. Stack-safe iterative trampoline (15,000+ deep flat-map binds)
;;;;   2. All 5 `Exit` channels (`Succeeded`, `Failed`, `Defected`, `Interrupted`, `FinalizationFailed`)
;;;;   3. `Scope` & `acquire-release` strict LIFO uninterruptible finalizers on every exit channel
;;;;   4. Structured concurrency (`fork`, `fiber-join`, `interrupt`, `race`, `all-concurrent`,
;;;;      `for-each-concurrent`, `Ref`, `SynchronizedRef`, `SubscriptionRef`, `Deferred`,
;;;;      `Latch`, `Semaphore`, `PartitionedSemaphore`, `Queue`, `PubSub`, `Watch`, `Reactivity`)
;;;;   5. Pull-based `Stream` / `Sink`, `ResourcePool`, `RequestResolver`, `Layer`
;;;;   6. `Schema` refinements, `SchemaIssue` path diagnostics, strict 64-bit `parse-i64`, & `JsonWriter`
;;;;   7. Live `libmandrill_runtime` + `FiberScheduler` + `EventRing` integration:
;;;;      PingComplete, PreparedTokioClock sleep/UTC/timeout/retry, Cron, RegionalCache (`cache-clear`),
;;;;      CSPRNG Random (`random-range`), Config, Metrics (`Counter`/`Gauge`/`Histogram`),
;;;;      0-cap `json-encode`, and 0-leak / 0-unsettled-handle teardown audit
;;;;   8. Compile-time negative proofs: underbudgeted `effect-budget:verified-budget`
;;;;      rejected at macroexpansion time; missing `HasSql` capability rejected by Coalton 0.2!

(defpackage #:effect-tests-ct
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:str #:coalton/string))
  (:export
   #:test-stack-safe-flat-map
   #:test-all-five-exit-channels
   #:test-scope-lifo-finalizers
   #:test-concurrency-primitives
   #:test-streams-and-sinks
   #:test-pool-resolver-layer
   #:test-schema-and-refinements
   #:test-live-runtime-integration
   #:test-first-imposition-brackets))

(in-package #:effect-tests-ct)

;; ---------------------------------------------------------------------------
;; Domain Types & Named Test Constants
;; ---------------------------------------------------------------------------

(eff:def-record SampleOrder (:prefix sample-order :json cl:t)
  (:order-code :string :json "code")
  (:qty-cents  :i64    :json "cents")
  (:express    :bool   :json "express"))

(eff:def-schema sample-order-schema
  (:map SampleOrder
    (:order-code (:string :non-empty cl:t) :key "code")
    (:qty-cents  (:i64 :min 1 :max 1000000) :key "cents")
    (:express    :bool :key "express")))

(eff:def-record SampleAddress (:prefix sample-address :eq cl:t)
  (:street  :string)
  (:country :string))

(eff:def-schema sample-address-schema
  (:map SampleAddress
    (:street  (:string :non-empty cl:t))
    (:country (:enum "FI" "UA"))))

(coalton-toplevel

  (declare +test-json-max-depth+ UFix)
  (define +test-json-max-depth+ 16)

  (declare +test-trampoline-depth+ UFix)
  (define +test-trampoline-depth+ 15000)

  (define-instance (eff:JsonDecode SampleOrder)
    (define (eff:json-decode-value jv)
      (eff:schema-decode (sample-order-schema) jv)))

  (define (%build-deep-chain remaining acc)
    (if (== remaining 0)
        acc
        (%build-deep-chain (- remaining 1)
                           (eff:eff-flat-map acc (fn (n) (eff:eff-succeed (+ n 1)))))))

  (define (%scope-lifo-scenario mode)
    (do
      (log-ref <- (eff:ref-make (the (List I64) Nil)))
      (eff:eff-exit
       (eff:with-scope
        (fn (sc)
          (do
            (eff:acquire-release sc (eff:eff-succeed (the I64 1))
                                 (fn (id) (eff:ref-update log-ref (fn (xs) (Cons id xs)))))
            (eff:acquire-release sc (eff:eff-succeed (the I64 2))
                                 (fn (id) (eff:ref-update log-ref (fn (xs) (Cons id xs)))))
            (eff:acquire-release sc (eff:eff-succeed (the I64 3))
                                 (fn (id) (eff:ref-update log-ref (fn (xs) (Cons id xs)))))
            (cond
              ((== mode "ok")   (eff:eff-unit))
              ((== mode "fail") (eff:eff-fail "expected-fail"))
              ((== mode "die")  (eff:eff-die "expected-defect"))
              (True             (eff:eff-interrupt)))))))
      ;; Finalizers push onto head in execution order (3, 2, 1), so reverse => (3 2 1)
      (eff:eff-map reverse (eff:ref-get log-ref)))))

;; ---------------------------------------------------------------------------
;; Test 1: Stack-Safe 15,000-Deep Flat-Map Chain
;; ---------------------------------------------------------------------------

(eff:def-fn test-stack-safe-flat-map (-> :bool)
  (let ((chain (%build-deep-chain +test-trampoline-depth+
                                  (the (eff:Effect Unit String UFix) (eff:eff-succeed 0)))))
    (== (eff:run-effect-sync chain Unit)
        (the (eff:Exit String UFix) (eff:Succeeded +test-trampoline-depth+)))))

;; ---------------------------------------------------------------------------
;; Test 2: All 5 Exit Channels + FinalizationFailed Escalation + Catch/Fold
;; ---------------------------------------------------------------------------

(eff:def-fn test-all-five-exit-channels (-> :bool)
  (let ((ok-ex   (eff:run-effect-sync (the (eff:Effect Unit String I64) (eff:eff-succeed 42)) Unit))
        (fail-ex (eff:run-effect-sync (the (eff:Effect Unit String I64) (eff:eff-fail "boom")) Unit))
        (die-ex  (eff:run-effect-sync (the (eff:Effect Unit String I64) (eff:eff-die "invariant")) Unit))
        (int-ex  (eff:run-effect-sync (the (eff:Effect Unit String I64) (eff:eff-interrupt)) Unit))
        (fin-ex  (eff:run-effect-sync
                  (eff:eff-ensuring (the (eff:Effect Unit String I64) (eff:eff-succeed 7))
                                    (the (eff:Effect Unit String Unit) (eff:eff-fail "cleanup-err")))
                  Unit))
        (caught  (eff:run-effect-sync
                  (eff:eff-catch-all (the (eff:Effect Unit String I64) (eff:eff-fail "recoverable"))
                                     (fn (_) (eff:eff-succeed 99)))
                  Unit))
        (folded  (eff:run-effect-sync
                  (eff:eff-fold-cause
                   (the (eff:Effect Unit String I64) (eff:eff-die "defect-msg"))
                   (fn (ex)
                     (match ex
                       ((eff:Defected m) (eff:eff-succeed m))
                       (_ (eff:eff-succeed "wrong")))))
                  Unit)))
    (and (== ok-ex (eff:Succeeded 42))
         (== fail-ex (eff:Failed "boom"))
         (eff:exit-defected? die-ex)
         (eff:exit-interrupted? int-ex)
         (eff:exit-finalization-failed? fin-ex)
         (== caught (the (eff:Exit String I64) (eff:Succeeded 99)))
         (== folded (the (eff:Exit String String) (eff:Succeeded "defect-msg"))))))

;; ---------------------------------------------------------------------------
;; Test 3: Scope & Acquire-Release Strict LIFO Finalizers Across Exit Channels
;; ---------------------------------------------------------------------------

(eff:def-fn test-scope-lifo-finalizers (-> :bool)
  (let ((expected (the (eff:Exit String (List I64))
                       (eff:Succeeded (make-list (the I64 3) 2 1)))))
    (and (== (eff:run-effect-sync (%scope-lifo-scenario "ok") Unit) expected)
         (== (eff:run-effect-sync (%scope-lifo-scenario "fail") Unit) expected)
         (== (eff:run-effect-sync (%scope-lifo-scenario "die") Unit) expected)
         (== (eff:run-effect-sync (%scope-lifo-scenario "interrupt") Unit) expected))))

;; ---------------------------------------------------------------------------
;; Test 4: Concurrency Primitives (Fork, Interrupt, Race, All, Ref, SyncRef,
;;         SubRef, Deferred, Latch, Semaphore, PSEM, Queue, PubSub, Watch, Reactivity)
;; ---------------------------------------------------------------------------

(eff:def-fn test-concurrency-primitives (-> :bool)
  (let ((prog
          (do
            ;; Ref + SynchronizedRef + SubscriptionRef
            (r       <- (eff:ref-make (the I64 10)))
            (eff:ref-update r (fn (x) (+ x 5)))
            (r-val   <- (eff:ref-get r))

            (sr      <- (eff:sync-ref-make (the I64 20)))
            (sr-prev <- (eff:sync-ref-modify-effect sr (fn (x) (eff:eff-succeed (Tuple x (+ x 7))))))
            (sr-next <- (eff:sync-ref-get sr))

            (subr    <- (eff:sub-ref-make "v0"))
            (sub-v1  <- (eff:sub-ref-set subr "v1"))
            (sub-cur <- (eff:sub-ref-get subr))

            ;; Deferred + Fork + Join
            (gate      <- (eff:deferred-make))
            (child     <- (eff:fork (eff:eff-map (fn (n) (* n 2)) (eff:deferred-await gate))))
            (eff:deferred-succeed gate (the I64 21))
            (child-res <- (eff:fiber-join child))

            ;; Cooperative Interrupt of a Parked Fiber Runs Finalizer Uninterruptibly
            (cleaned     <- (eff:ref-make False))
            (started     <- (eff:deferred-make))
            (never       <- (eff:deferred-make))
            (parked      <- (eff:fork
                             (eff:eff-ensuring
                              (do
                                (eff:deferred-succeed started Unit)
                                (the (eff:Effect Unit String I64) (eff:deferred-await never)))
                              (eff:ref-set cleaned True))))
            (eff:deferred-await started)
            (int-exit    <- (eff:interrupt parked))
            (was-cleaned <- (eff:ref-get cleaned))

            ;; Latch
            (lt <- (eff:latch-make 2))
            (eff:fork (do (eff:latch-count-down lt)
                          (eff:latch-count-down lt)))
            (eff:latch-await lt)
            (lt-open <- (eff:latch-open? lt))

            ;; Semaphore & PartitionedSemaphore
            (sem       <- (eff:semaphore-make 2))
            (sem-val   <- (eff:semaphore-with-permits sem 2 (eff:eff-succeed (the I64 77))))
            (sem-avail <- (eff:semaphore-available sem))
            (psem      <- (eff:psem-make 1))
            (psem-val  <- (eff:psem-with-permits psem "tenant-a" 1 (eff:eff-succeed (the I64 88))))

            ;; Bounded Queue + PubSub
            (q  <- (eff:queue-bounded 4))
            (eff:queue-offer q (the I64 101))
            (eff:queue-offer q (the I64 202))
            (q1 <- (eff:queue-take q))
            (q2 <- (eff:queue-take q))

            (ps     <- (eff:pubsub-bounded 4))
            (ps-sum <- (eff:with-scope
                        (fn (sc)
                          (do
                            (s1        <- (eff:pubsub-subscribe sc ps))
                            (s2        <- (eff:pubsub-subscribe sc ps))
                            (delivered <- (eff:pubsub-publish ps (the I64 55)))
                            (a         <- (eff:queue-take s1))
                            (b         <- (eff:queue-take s2))
                            (eff:eff-succeed
                             (match (Tuple a b)
                               ((Tuple (Some x) (Some y)) (if (== delivered 2) (+ x y) 0))
                               (_ 0)))))))

            ;; Watch & Reactivity
            (w     <- (eff:watch-make "init"))
            (w-v0  <- (eff:watch-version w))
            (eff:fork (eff:eff-void (eff:watch-set w "updated")))
            (w-chg <- (eff:watch-changed w w-v0))

            (react <- (eff:reactivity-make))
            (rv0   <- (eff:reactivity-version react "menu"))
            (eff:fork (eff:eff-void (eff:reactivity-invalidate react "menu")))
            (rv1   <- (eff:reactivity-await-change react "menu" rv0))

            ;; Race & For-Each-Concurrent
            (slow-gate <- (eff:deferred-make))
            (race-win  <- (eff:race (eff:eff-succeed "fast")
                                    (eff:deferred-await slow-gate)))
            (conc-list <- (eff:for-each-concurrent (make-list (the I64 1) 2 3 4)
                                                   (fn (x) (eff:eff-succeed (* x 10)))))

            (eff:eff-succeed
             (and (== r-val 15)
                  (== sr-prev 20)
                  (== sr-next 27)
                  (== sub-v1 1)
                  (== sub-cur "v1")
                  (== child-res 42)
                  (eff:exit-interrupted? int-exit)
                  was-cleaned
                  lt-open
                  (== sem-val 77)
                  (== sem-avail 2)
                  (== psem-val 88)
                  (== q1 (Some 101))
                  (== q2 (Some 202))
                  (== ps-sum 110)
                  (== (snd w-chg) "updated")
                  (> rv1 rv0)
                  (== race-win "fast")
                  (== conc-list (make-list 10 20 30 40)))))))
    (== (eff:run-effect-sync (the (eff:Effect Unit String Boolean) prog) Unit)
        (eff:Succeeded True))))

;; ---------------------------------------------------------------------------
;; Test 5: Pull-Based Streams & Sinks
;; ---------------------------------------------------------------------------

(eff:def-fn test-streams-and-sinks (-> :bool)
  (let ((prog
          (do
            (let s1 =
              (eff:stream-take
               3
               (eff:stream-drop
                1
                (eff:stream-map
                 (fn (n) (* n 2))
                 (eff:stream-filter
                  (fn (n) (== (mod n 2) 0))
                  (eff:stream-from-list (make-list (the I64 1) 2 3 4 5 6 7 8 9 10)))))))
            ;; Even: 2,4,6,8,10 -> *2: 4,8,12,16,20 -> drop 1: 8,12,16,20 -> take 3: 8,12,16
            (collected <- (eff:stream-run-sink s1 (eff:sink-collect-all)))
            (total     <- (eff:stream-run-sink (eff:stream-from-list collected)
                                               (eff:sink-fold (fn (a b) (+ a b)) (the I64 0))))
            (cnt       <- (eff:stream-run-sink (eff:stream-from-list collected) (eff:sink-count)))
            (eff:eff-succeed
             (and (== collected (make-list (the I64 8) 12 16))
                  (== total 36)
                  (== cnt 3))))))
    (== (eff:run-effect-sync (the (eff:Effect Unit String Boolean) prog) Unit)
        (eff:Succeeded True))))

;; ---------------------------------------------------------------------------
;; Test 6: ResourcePool, RequestResolver Deduplication, & Scoped Layer DI
;; ---------------------------------------------------------------------------

(eff:def-fn test-pool-resolver-layer (-> :bool)
  (let ((prog
          (do
            ;; ResourcePool reuses items up to max-size=2 and releases all on Scope exit
            (acquired-cnt <- (eff:ref-make (the I64 0)))
            (released-cnt <- (eff:ref-make (the I64 0)))
            (pool-sum     <-
              (eff:with-scope
               (fn (sc)
                 (do
                   (pool <- (eff:pool-make
                             sc 2
                             (eff:ref-modify acquired-cnt (fn (n) (Tuple (+ n 1) (+ n 1))))
                             (fn (_) (eff:ref-update released-cnt (fn (n) (+ n 1))))))
                   (v1   <- (eff:pool-with-resource pool eff:eff-succeed))
                   (v2   <- (eff:pool-with-resource pool eff:eff-succeed))
                   (eff:eff-succeed (+ v1 v2))))))
            (acq <- (eff:ref-get acquired-cnt))
            (rel <- (eff:ref-get released-cnt))

            ;; RequestResolver deduplicates ["a" "b" "a" "c" "b"] into 3 unique keys in 1 batch!
            (batch-calls <- (eff:ref-make (the I64 0)))
            (unique-seen <- (eff:ref-make (the UFix 0)))
            (let resolver =
              (eff:resolver-make
               (fn (keys)
                 (do
                   (eff:ref-update batch-calls (fn (n) (+ n 1)))
                   (eff:ref-set unique-seen (eff:list-count keys))
                   (eff:eff-succeed (map (fn (k) (Tuple k (str:upcase k))) keys))))))
            (resolved <- (eff:resolver-execute-batch resolver (make-list "a" "b" "a" "c" "b")))
            (b-calls  <- (eff:ref-get batch-calls))
            (u-seen   <- (eff:ref-get unique-seen))

            ;; Scoped Layer composition & teardown
            (lyr-torn-down <- (eff:ref-make False))
            (let lyr1 =
              (eff:layer-scoped
               (fn (sc)
                 (eff:acquire-release sc (eff:eff-succeed "db-conn")
                                      (fn (_) (eff:ref-set lyr-torn-down True))))))
            (let lyr2 =
              (eff:layer-effect
               (eff:eff-asks (fn (conn) (eff:cat conn ":ready")))))
            (lyr-res    <- (eff:layer-provide (eff:layer-compose lyr1 lyr2) (eff:eff-ask)))
            (lyr-closed <- (eff:ref-get lyr-torn-down))

            (eff:eff-succeed
             (and (== acq 1)
                  (== rel 1)
                  (== pool-sum 2)
                  (== b-calls 1)
                  (== u-seen 3)
                  (== resolved (make-list (Some "A") (Some "B") (Some "A") (Some "C") (Some "B")))
                  (== lyr-res "db-conn:ready")
                  lyr-closed)))))
    (== (eff:run-effect-sync (the (eff:Effect Unit String Boolean) prog) Unit)
        (eff:Succeeded True))))

;; ---------------------------------------------------------------------------
;; Test 7: Schema Refinements, Structured SchemaIssue Paths, JSON Parser, &
;;         Strict 64-Bit `parse-i64` Overflow Rejection
;; ---------------------------------------------------------------------------

(eff:def-fn test-schema-and-refinements (-> :bool)
  (let ((good-json     "{\"code\":\"LATTE-1\",\"cents\":550,\"express\":true}")
        (bad-json      "{\"code\":\"\",\"cents\":500,\"express\":true}")
        (bad-list-json "[10, 999, 5]"))
    (let ((ok-dec
            (match (the (Result eff:SchemaError SampleOrder)
                        (eff:json-decode-string +test-json-max-depth+ good-json))
              ((Ok ord) (and (== (.order-code ord) "LATTE-1")
                             (== (.qty-cents ord) 550)
                             (.express ord)))
              ((Err _) False)))
          (bad-field-path
            (match (the (Result eff:SchemaError SampleOrder)
                        (eff:json-decode-string +test-json-max-depth+ bad-json))
              ((Err e)
               (match (eff:schema-error-issues e)
                 ((Cons iss _) (== (eff:schema-issue-format iss) "code: string must not be empty"))
                 ((Nil) False)))
              ((Ok _) False)))
          (bad-list-path
            (match (do
                     (jv <- (eff:json-parse-value +test-json-max-depth+ bad-list-json))
                     (eff:schema-decode (eff:schema-spec (:list (:i64 :min 1 :max 100))) jv))
              ((Err e)
               (match (eff:schema-error-issues e)
                 ((Cons iss _)
                  (== (eff:schema-issue-format iss) "[1]: integer must be within [1, 100]"))
                 ((Nil) False)))
              ((Ok _) False)))
          (malli-addr-ok
            (match (do
                     (jv <- (eff:json-parse-value +test-json-max-depth+ "{\"street\":\"Mannerheimintie 1\",\"country\":\"FI\"}"))
                     (a  <- (eff:schema-decode (sample-address-schema) jv))
                     (eff:schema-decode (sample-address-schema) (eff:schema-encode (sample-address-schema) a)))
              ((Ok a) (== a (SampleAddress "Mannerheimintie 1" "FI")))
              ((Err _) False)))
          (malli-enum-rejected
            (match (do
                     (jv <- (eff:json-parse-value +test-json-max-depth+ "{\"street\":\"Main St\",\"country\":\"XX\"}"))
                     (eff:schema-decode (sample-address-schema) jv))
              ((Err e)
               (match (eff:schema-error-issues e)
                 ((Cons iss _) (== (eff:schema-issue-format iss) "country: expected one of: FI, UA"))
                 ((Nil) False)))
              ((Ok _) False)))
          ;; Strict signed 64-bit integer bounds: [-2^63, 2^63 - 1]
          (parse-i64-ok
            (and (== (eff:parse-i64 "9223372036854775807") (Some 9223372036854775807))
                 (== (eff:parse-i64 "-9223372036854775808") (Some -9223372036854775808))
                 (== (eff:parse-i64 "  -42  ") (Some -42))
                 (== (eff:parse-i64 "9223372036854775808") None)
                 (== (eff:parse-i64 "-9223372036854775809") None)
                 (== (eff:parse-i64 "99999999999999999999999999999") None)
                 (== (eff:parse-i64 "") None)
                 (== (eff:parse-i64 "12abc") None))))
      (and ok-dec bad-field-path bad-list-path malli-addr-ok malli-enum-rejected parse-i64-ok))))

;; ---------------------------------------------------------------------------
;; Test 8: Full Live `libmandrill_runtime` + `FiberScheduler` + `EventRing` Suite
;; ---------------------------------------------------------------------------

(eff:def-fn test-live-runtime-integration ((verified-budget-plist :raw) -> :bool)
  (let ((slot-cap (eff:budget-cap :per-slot verified-budget-plist :event-ring-bytes))
        (val-cap  (eff:budget-cap :per-slot verified-budget-plist :event-ring-bytes :divisor 4)))
    (let ((workflow
            (do
              ;; 1. Async EventRing PingComplete round-trip
              (ping-ev <- (eff:scheduler-submit-ping 4242))
              (let ping-ok = (== (eff:async-event-aux-id ping-ev) 4242))

              ;; 2. PreparedTokioClock monotonic now + wall-clock UTC ms + async TimerFired sleep + retry
              (t0   <- (eff:clock-now-ns))
              (utc0 <- (eff:clock-utc-ms))
              (eff:clock-sleep (eff:duration-millis 15))
              (t1   <- (eff:clock-now-ns))
              (utc1 <- (eff:clock-utc-ms))
              (let clock-ok = (and (> t1 t0) (> utc0 0) (>= utc1 utc0)))

              (attempts  <- (eff:ref-make (the I64 0)))
              (retry-val <-
                (eff:eff-map-error
                 eff:RtInternalDefect
                 (eff:eff-retry
                  (eff:schedule-spec :exponential (eff:duration-millis 2) :factor 2 :recurs 3 :jitter cl:t)
                  (do
                    (n <- (eff:ref-modify attempts (fn (x) (Tuple (+ x 1) (+ x 1)))))
                    (if (< n 3) (eff:eff-fail "transient") (eff:eff-succeed n))))))
              (let retry-ok = (== retry-val 3))

              ;; 3. Rust Calendar Cron (`crates/effect/src/cron.rs`)
              (cron-expr <- (eff:eff-from-result (eff:cron-expr-make "0 */15 * * * *")))
              ;; 2026-01-01T00:00:00Z = 1767225600000 ms -> next = +15 min (900000 ms)
              (next-ms   <- (eff:cron-next-utc cron-expr 1767225600000))
              (let cron-ok = (== next-ms 1767226500000))

              ;; 4. Rust Regional `JsonWriter` 0-cap `eff:json-encode` + round-trip decode
              (encoded-json <- (eff:json-encode (SampleOrder "ESPRESSO-9" 450 True)))
              (let json-ok =
                (match (the (Result eff:SchemaError SampleOrder)
                            (eff:json-decode-string +test-json-max-depth+ encoded-json))
                  ((Ok decoded)
                   (and (== (.order-code decoded) "ESPRESSO-9")
                        (== (.qty-cents decoded) 450)
                        (.express decoded)))
                  ((Err _) False)))

              ;; 5. Rust Regional TTL Cache (`REGION_EVENT_RING`): put, get, invalidate, & `cache-clear`
              (cache <- (eff:cache-config :max-entries 16 :max-total-bytes slot-cap))
              (let k1 = (eff:octets-from-string "drink:espresso"))
              (let v1 = (eff:octets-from-string "450"))
              (let k2 = (eff:octets-from-string "drink:latte"))
              (let v2 = (eff:octets-from-string "550"))
              (eff:cache-put cache k1 v1 (eff:duration-seconds 30))
              (eff:cache-put cache k2 v2 (eff:duration-seconds 30))
              (hit1    <- (eff:cache-get cache k1))
              (removed <- (eff:cache-invalidate cache k1))
              (hit2    <- (eff:cache-get cache k1))
              (hit-k2  <- (eff:cache-get cache k2))
              (eff:cache-clear cache)
              (after-clear <- (eff:cache-get cache k2))
              (let cache-ok =
                (and (== hit1 (Some v1))
                     removed
                     (== hit2 None)
                     (== hit-k2 (Some v2))
                     (== after-clear None)))

              ;; 6. Rust CSPRNG Random (`random-hex` + `random-range` valid & invalid-bounds rejection)
              (r1          <- (eff:random-hex 16))
              (r2          <- (eff:random-hex 16))
              (rng-v       <- (eff:random-range 10 20))
              (bad-rng     <- (eff:eff-exit (eff:random-range 20 10)))
              (let rand-ok =
                (and (== (str:length r1) 32)
                     (not (== r1 r2))
                     (>= rng-v 10)
                     (< rng-v 20)
                     (eff:exit-failed? bad-rng)))

              ;; 7. Rust Config env lookup (two-phase sizing via `eff:config-get`)
              (missing-env <-
                (eff:eff-map-error
                 (fn (_) (eff:RtInternalDefect "config error"))
                 (eff:config-get "MANDRILL_DEFINITELY_UNSET_VAR_9911")))
              (let cfg-ok = (== missing-env None))

              ;; 8. Metrics (`MetricCounter`, `MetricGauge`, `MetricHistogram`)
              (ctr       <- (eff:metric-counter-make "effect_test_ops" "Phase 3 test counter"))
              (ctr-total <- (eff:metric-counter-inc ctr 5))
              (ctr-read  <- (eff:metric-counter-get ctr))
              (gauge     <- (eff:metric-gauge-make "effect_test_depth" 0.0d0))
              (eff:metric-gauge-set gauge 12.5d0)
              (gauge-val <- (eff:metric-gauge-get gauge))
              (hist      <- (eff:metric-histogram-make "effect_test_latency_ms"))
              (eff:metric-histogram-observe hist 1.5d0)
              (h-cnt1    <- (eff:metric-histogram-observe hist 2.5d0))
              (h-cnt2    <- (eff:metric-histogram-count hist))
              (h-sum     <- (eff:metric-histogram-sum hist))
              (let metric-ok =
                (and (== ctr-total 5)
                     (== ctr-read 5)
                     (== gauge-val 12.5d0)
                     (== h-cnt1 2)
                     (== h-cnt2 2)
                     (== h-sum 4.0d0)))

              ;; 9. Data-driven `eff:http-request` builder
              (http-req <- (eff:eff-map-error
                            (fn (_) (eff:RtInternalDefect "http-request"))
                            (eff:eff-from-result
                             (eff:http-request :get "https://example.test/health"
                                               :headers ((:accept "application/json"))
                                               :timeout (eff:ms 5 s)
                                               :max-bytes val-cap))))
              (let http-req-ok =
                (and (== (.hreq-url http-req) "https://example.test/health")
                     (== (.hreq-timeout-ms http-req) 5000)
                     (== (.hreq-max-response-bytes http-req) val-cap)))

              (eff:eff-succeed
               (and ping-ok clock-ok retry-ok cron-ok json-ok cache-ok rand-ok cfg-ok metric-ok http-req-ok)))))
      (match (eff:run-budget :budget verified-budget-plist
                             :scheduler (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)
                             :env eff:make-default-runtime-env
                             :effect workflow)
        ((Ok (Tuple (eff:Succeeded passed) report))
         (and passed (eff:shutdown-report-clean? report)))
        (_ False)))))

;; ---------------------------------------------------------------------------
;; Test 9: First-Imposition Contractions — Builders & Scoped `with-*` Brackets
;; ---------------------------------------------------------------------------

(eff:def-fn test-first-imposition-brackets ((verified-budget-plist :raw) -> :bool)
  (let ((sched-ok
          (let ((dflt   (eff:scheduler-config))
                (custom (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)))
            (and (== (.worker-count dflt) 1)
                 (== (.poll-batch-size dflt) 16)
                 (== (.poll-timeout-ms dflt) 25)
                 (== (.worker-count custom) 2)
                 (== (.poll-batch-size custom) 16)
                 (== (.poll-timeout-ms custom) 25))))
        (policy-default (eff:runtime-policy))
        (policy-reuse   (eff:runtime-policy :memory-policy :prepared-reuse))
        (with-rt-ok
          (match (eff:run-effect-sync
                  (the (eff:Effect Unit eff:RuntimeError (Tuple Boolean eff:ShutdownReport))
                       (eff:with-runtime verified-budget-plist
                         (fn (rt-h)
                           (eff:eff-succeed
                            (and (match (eff:runtime-memory-report rt-h)
                                   ((Ok _) True)
                                   ((Err _) False))
                                 (match (eff:scheduler-create rt-h (eff:scheduler-config :workers 0))
                                   ((Err _) True)
                                   ((Ok _) False)))))))
                  Unit)
            ((eff:Succeeded (Tuple rt-ok report)) (and rt-ok (eff:shutdown-report-clean? report)))
            (_ False))))
    (match (Tuple policy-default policy-reuse)
      ((Tuple (Ok _) (Ok pol-reuse))
       (let ((workflow
               (do
                 ;; 1. Managed regional `MemoryScope` + buffer/text/slot-pool/frame-pool/native-domain/native-alloc
                 (mem-ok <-
                   (eff:with-memory-scope (eff:bytes 256 kb) eff:PolicyPreparedReuse 64
                     (fn (sc)
                       (do
                         (buf-ok <-
                           (eff:with-regional-buffer sc 64
                             (fn (buf)
                               (do
                                 (eff:regional-buffer-write buf (eff:octets-from-string "fi-buf"))
                                 (out <- (eff:regional-buffer-read buf))
                                 (eff:eff-succeed (eff:octets-equal? out (eff:octets-from-string "fi-buf")))))))
                         (txt-ok <-
                           (eff:with-regional-text sc 64
                             (fn (txt)
                               (do
                                 (eff:regional-text-push txt "fi-txt")
                                 (out <- (eff:regional-text-read txt))
                                 (eff:eff-succeed (== out "fi-txt"))))))
                         (sp-ok <-
                           (eff:with-slot-pool sc (eff:slot-pool-config :count 2 :buf-bytes (eff:bytes 64 b))
                             (fn (sp)
                               (do
                                 (usage <- (eff:slot-pool-usage sp))
                                 (eff:eff-succeed (> (eff:slot-pool-usage-capacity usage) 0))))))
                         (fp-ok <-
                           (eff:with-frame-pool sc (eff:frame-pool-config :count 2 :frame-bytes (eff:bytes 64 b) :align 8)
                             (fn (fp)
                               (do
                                 (usage <- (eff:frame-pool-usage fp))
                                 (eff:eff-succeed (> (eff:slot-pool-usage-capacity usage) 0))))))
                         (nd-ok <-
                           (eff:with-native-domain sc (eff:native-domain-config :class-bytes (eff:bytes 64 b) :align 8 :slots 2)
                             (fn (dom)
                               (eff:with-native-alloc dom 64 8
                                 (fn (alloc)
                                   (do
                                     (eff:native-alloc-write alloc (eff:octets-from-string "fi-na"))
                                     (out <- (eff:native-alloc-read alloc))
                                     (eff:eff-succeed
                                      (and (== (eff:octets-length out) 64)
                                           (match (eff:octets->string out)
                                             ((Ok s) (eff:str-starts-with? s "fi-na"))
                                             ((Err _) False))))))))))
                         (eff:eff-succeed (and buf-ok txt-ok sp-ok fp-ok nd-ok))))))

                 ;; 2. Regional `Prepared*` concurrency brackets
                 (pq-ok <-
                   (eff:with-prepared-queue (eff:prepared-queue-config :capacity 4 :producers 2 :takers 2)
                     (fn (pq)
                       (do
                         (eff:prepared-queue-offer pq (eff:octets-from-string "q1") 100)
                         (out <- (eff:prepared-queue-take pq 100))
                         (eff:eff-succeed (eff:octets-equal? out (eff:octets-from-string "q1")))))))
                 (pps-ok <-
                   (eff:with-prepared-pubsub
                     (eff:prepared-pubsub-config :capacity 4 :overflow eff:PubSubDropOldest :replay 1 :retain-current True :publishers 2 :subscribers 2)
                     (fn (pps)
                       (eff:with-prepared-subscription pps
                         (fn (psub)
                           (do
                             (eff:prepared-pubsub-publish pps (eff:octets-from-string "ev1") 100)
                             (ev <- (eff:prepared-subscription-take psub 100))
                             (eff:eff-succeed
                              (match ev
                                ((eff:PreparedSubItem bs) (eff:octets-equal? bs (eff:octets-from-string "ev1")))
                                (_ False)))))))))
                 (cbps-ok <-
                   (eff:with-prepared-callback-pubsub
                     (eff:prepared-callback-pubsub-config :capacity 4 :overflow eff:CallbackDropOldest :replay 1 :contention eff:CallbackContentionDropNewest :subscribers 2)
                     (fn (cbps)
                       (do
                         (rep <- (eff:prepared-callback-pubsub-try-publish cbps (eff:octets-from-string "cb1")))
                         (eff:eff-succeed (== (eff:cb-report-status rep) eff:CallbackAccepted))))))
                 (pw-ok <-
                   (eff:with-prepared-watch
                     (eff:prepared-watch-config :receivers 2 :versions 4 :initial (eff:octets-from-string "w0"))
                     (fn (pw)
                       (do
                         (eff:prepared-watch-publish pw (eff:octets-from-string "w1"))
                         (out <- (eff:prepared-watch-borrow pw))
                         (eff:eff-succeed (eff:octets-equal? out (eff:octets-from-string "w1")))))))
                 (psem-ok <-
                   (eff:with-prepared-semaphore (eff:prepared-semaphore-config :capacity 2 :initial 2 :waiters 2)
                     (fn (psem)
                       (eff:with-prepared-permit psem 1 100
                         (fn (_)
                           (do
                             (avail <- (eff:prepared-semaphore-available psem))
                             (eff:eff-succeed (== avail 1))))))))
                 (pgate-ok <-
                   (eff:with-prepared-gate 2
                     (fn (pgate)
                       (eff:eff-map (fn (_) True) (eff:prepared-gate-close pgate)))))
                 (ppsem-ok <-
                   (eff:with-prepared-part-sem (eff:prepared-part-sem-config :cap-per-part 2 :partitions 4 :waiters-per-part 2)
                     (fn (ppsem)
                       (do
                         (opt <- (eff:prepared-part-sem-try-acquire ppsem "tenant-1" 1))
                         (match opt
                           ((Some p) (eff:eff-map (fn (_) True) (eff:prepared-permit-release p)))
                           ((None)   (eff:eff-succeed False)))))))
                 (pdef-ok <-
                   (eff:with-prepared-deferred 2
                     (fn (pdef)
                       (do
                         (eff:prepared-deferred-publish pdef 0 (eff:octets-from-string "done"))
                         (out <- (eff:prepared-deferred-wait pdef 100))
                         (eff:eff-succeed
                          (match out
                            ((eff:PreparedDeferredOk bs) (eff:octets-equal? bs (eff:octets-from-string "done")))
                            (_ False)))))))
                 (platch-ok <-
                   (eff:with-prepared-latch 2
                     (fn (platch)
                       (do
                         (eff:prepared-latch-open platch)
                         (eff:eff-map (fn (_) True) (eff:prepared-latch-wait platch 100))))))
                 (paref-ok <-
                   (eff:with-prepared-atomic-ref (eff:octets-from-string "a0")
                     (fn (paref)
                       (do
                         (eff:prepared-atomic-ref-swap paref (eff:octets-from-string "a1"))
                         (out <- (eff:prepared-atomic-ref-get paref))
                         (eff:eff-succeed (eff:octets-equal? out (eff:octets-from-string "a1")))))))
                 (psref-ok <-
                   (eff:with-prepared-sync-ref
                     (eff:prepared-sync-ref-config :versions 4 :waiters 2 :initial (eff:octets-from-string "s0"))
                     (fn (psref)
                       (do
                         (eff:prepared-sync-ref-update psref (eff:octets-from-string "s1") 100)
                         (out <- (eff:prepared-sync-ref-read psref))
                         (eff:eff-succeed (eff:octets-equal? out (eff:octets-from-string "s1")))))))
                 (psubref-ok <-
                   (eff:with-prepared-sub-ref
                     (eff:prepared-sub-ref-config :capacity 4 :overflow eff:PubSubDropOldest :subscribers 2 :initial (eff:octets-from-string "r0"))
                     (fn (psubref)
                       (do
                         (out <- (eff:prepared-sub-ref-read psubref))
                         (eff:eff-succeed (eff:octets-equal? out (eff:octets-from-string "r0")))))))
                 (ppool-ok <-
                   (eff:with-prepared-pool (eff:prepared-pool-config :capacity 2 :idle-ttl-ms (eff:ms 1 m))
                     (fn (ppool)
                       (eff:with-prepared-pool-lease ppool
                         (fn (acq)
                           (eff:eff-succeed (> (eff:pool-acquire-token acq) 0)))))))

                 ;; 3. Opt-in R16 engine brackets
                 (stm-ok <-
                   (eff:with-stm
                     (fn (stm)
                       (do
                         (rid <- (eff:stm-ref-create stm (eff:octets-from-string "v1")))
                         (res <- (eff:stm-ref-get stm rid))
                         (eff:eff-succeed (eff:octets-equal? (eff:stm-read-value res)
                                                             (eff:octets-from-string "v1")))))))
                 (kv-ok <-
                   (eff:with-persist-kv
                     (fn (kv)
                       (do
                         (eff:persist-kv-put kv (eff:octets-from-string "k1") (eff:octets-from-string "v1") 0)
                         (res <- (eff:persist-kv-get kv (eff:octets-from-string "k1")))
                         (eff:eff-succeed (eff:octets-equal? (eff:persist-kv-read-value res)
                                                             (eff:octets-from-string "v1")))))))
                 (pqueue-ok <-
                   (eff:with-persist-queue 4
                     (fn (pqueue)
                       (do
                         (eff:persist-queue-offer pqueue (eff:octets-from-string "job1"))
                         (clm <- (eff:persist-queue-claim pqueue))
                         (eff:persist-queue-settle pqueue
                                                   (eff:queue-claim-id clm)
                                                   (eff:queue-claim-gen clm)
                                                   eff:QueueSettleAck)
                         (eff:eff-succeed (eff:octets-equal? (eff:queue-claim-payload clm)
                                                             (eff:octets-from-string "job1")))))))
                 (rl-ok <-
                   (eff:with-ratelimit (eff:ratelimiter-config :limit 10 :window-ms (eff:ms 1 s) :min-limit 1 :max-limit 20)
                     (fn (rl)
                       (do
                         (chk <- (eff:ratelimit-check rl (eff:octets-from-string "ip-1")))
                         (eff:eff-succeed (eff:ratelimit-allowed? chk))))))
                 (wf-ok <-
                   (eff:with-workflow-engine (eff:workflow-engine-config :max-steps 8 :max-history 16)
                     (fn (wf)
                       (do
                         (res <- (eff:workflow-run wf "run-fi-1" "payload" 0))
                         (eff:eff-succeed (== (eff:workflow-run-result-status res) eff:WfCompletedOk))))))
                 (cl-ok <-
                   (eff:with-cluster 4
                     (fn (cl-h)
                       (do
                         (gen <- (eff:cluster-lease-acquire cl-h "order" "o-1" "node-a" 5000))
                         (eff:eff-succeed (> gen 0))))))
                 (el-ok <-
                   (eff:with-eventlog 16
                     (fn (el)
                       (do
                         (app <- (eff:eventlog-append el "ev-1" "created" (eff:octets-from-string "d1")))
                         (eff:eff-succeed (> (eff:eventlog-append-seq app) 0))))))
                 (rpc-ok <-
                   (eff:with-rpc 1024 4
                     (fn (rpc-h)
                       (do
                         (wire <- (eff:rpc-encode-envelope rpc-h eff:RpcEnvRequest 1 "c-1" "ping"
                                                           (eff:octets-from-string "hi")))
                         (dec  <- (eff:rpc-decode-envelope rpc-h wire))
                         (eff:eff-succeed (== (eff:rpc-meta-op-name (eff:rpc-decoded-meta dec)) "ping"))))))
                 (rx-ok <-
                   (eff:with-reactivity 16 8
                     (fn (rx)
                       (do
                         (eff:reactivity-atom-set rx "k" (eff:octets-from-string "v"))
                         (av <- (eff:reactivity-atom-get rx "k"))
                         (eff:eff-succeed (eff:octets-equal? (eff:reactivity-atom-value av)
                                                             (eff:octets-from-string "v")))))))

                 (eff:eff-succeed
                  (and mem-ok
                       pq-ok pps-ok cbps-ok pw-ok psem-ok pgate-ok ppsem-ok
                       pdef-ok platch-ok paref-ok psref-ok psubref-ok ppool-ok
                       stm-ok kv-ok pqueue-ok rl-ok wf-ok cl-ok el-ok rpc-ok rx-ok)))))
         (let ((sched-cfg (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)))
           (match (eff:run-budget-with-policy verified-budget-plist
                                              pol-reuse
                                              sched-cfg
                                              eff:make-default-runtime-env
                                              workflow)
             ((Ok (Tuple (eff:Succeeded passed) report))
              (and sched-ok with-rt-ok passed (eff:shutdown-report-clean? report)))
             (_ False)))))
      (_ False))))

;;; ---------------------------------------------------------------------------
;;; Common Lisp Test Runner & Compile-Time Negative Proof Suite
;;; ---------------------------------------------------------------------------

(defpackage #:effect-tests
  (:use #:cl)
  (:export #:run-all-effect-tests
           #:run-first-imposition-brackets-tests))

(in-package #:effect-tests)

(defparameter *effect-test-budget*
  (effect-budget:verified-budget
   :memory               (effect:bytes 16 mb)
   :workers              2
   :max-concurrency      32
   :panic-message-bytes  (effect:bytes 256 b)
   :event-ring           (:capacity 64 :producers 4 :takers 2 :bytes (effect:bytes 4 mb))
   :tokio                (:blocking-admission 8 :bytes (effect:bytes 2 mb))
   :error-detail-bytes   (effect:bytes 4 kb)
   :diagnostic-capacity  32)
  "Compile-time verified `cl/effect` test budget derived via Rust `compute-demand`.")

(defparameter *first-imposition-test-budget*
  (effect-budget:verified-budget
   :memory               (effect:bytes 128 mb)
   :process-bytes        (effect:bytes 16 mb)
   :workers              2
   :max-concurrency      16
   :panic-message-bytes  (effect:bytes 512 b)
   :event-ring           (:capacity 64 :producers 4 :takers 2 :bytes (effect:bytes 24 mb))
   :tokio                (:blocking-admission 8 :bytes (effect:bytes 4 mb))
   :rayon                (:workers 2 :admission 8 :bytes (effect:bytes 2 mb))
   :server-pct           15
   :html-pct             5
   :web-pct              5
   :error-detail-bytes   (effect:bytes 4 kb)
   :diagnostic-capacity  32)
  "Compile-time verified budget for First-Imposition bracket tests.")

(defun %assert-test (label passed)
  (unless passed
    (error "EFFECT TEST FAILED: ~A" label))
  (format t "  [PASS] ~A~%" label))

(defun test-compile-time-underbudget-rejection ()
  "Negative Proof: `effect-budget:verified-budget` MUST reject underbudgeted partitions at macroexpansion time."
  (handler-case
      (progn
        (macroexpand-1
         '(effect-budget:verified-budget
           :process-bytes            (effect:bytes 16 b)
           :event-ring-capacity      64
           :event-ring-producers     4
           :event-ring-takers        2
           :panic-message-bytes      (effect:bytes 256 b)
           :event-ring-bytes         (effect:bytes 16 b)
           :tokio-workers            2
           :tokio-task-admission     32
           :tokio-blocking-admission 8
           :tokio-timers             32
           :tokio-bytes              (effect:bytes 16 b)
           :error-detail-bytes       (effect:bytes 512 b)
           :diagnostic-capacity      16))
        nil)
    (mandrill-ffi:mandrill-budget-compile-error (e)
      (plusp (length (mandrill-ffi:budget-error-diagnostic e))))))

(defun test-compile-time-missing-capability-rejection ()
  "Negative Proof: Coalton 0.2 MUST reject running a `(HasSql :r)` effect against `DefaultRuntimeEnv`."
  (handler-case
      (let ((*package* (find-package '#:effect-tests-ct)))
        (eval
         (read-from-string
          "(cl:progn
             (eff:def-fn %needs-sql-proof (:constraints ((eff:HasSql :r))
                                           -> (eff:Effect :r eff:RuntimeError :unit))
               (eff:eff-asks (fn (env) (progn (eff:sql-handle env) Unit))))
             (eff:def-fn %bad-run-missing-sql ((env eff:DefaultRuntimeEnv)
                                               -> (eff:Exit eff:RuntimeError :unit))
               (eff:run-effect-sync (%needs-sql-proof) env)))"))
        nil)
    (error (c)
      (let ((msg (string-upcase (princ-to-string c))))
        (not (null (or (search "HASSQL" msg)
                       (search "UNKNOWN INSTANCE" msg)
                       (search "NO INSTANCE" msg))))))))

(defun run-first-imposition-brackets-tests ()
  "Execute First-Imposition contraction tests (builders & scoped `with-*` brackets)."
  (%assert-test "11. First-Imposition builders & scoped with-* brackets (MemoryScope/Prepared*/Engines + 0-leak teardown)"
                (coalton:call-coalton-function #'effect-tests-ct:test-first-imposition-brackets
                                               *first-imposition-test-budget*))
  t)

(defun run-all-effect-tests ()
  "Execute the complete Phase 3 `cl/effect` unit, integration, and negative compile-fail test suite."
  (format t "~%=== Running Phase 3 `cl/effect` Test Suite ===~%")
  (%assert-test "1. Stack-safe 15,000-deep flat-map chain"
                (coalton:coalton (effect-tests-ct:test-stack-safe-flat-map)))
  (%assert-test "2. All 5 Exit channels + FinalizationFailed escalation + catch/fold"
                (coalton:coalton (effect-tests-ct:test-all-five-exit-channels)))
  (%assert-test "3. Scope & acquire-release strict LIFO uninterruptible finalizers"
                (coalton:coalton (effect-tests-ct:test-scope-lifo-finalizers)))
  (%assert-test "4. Concurrency primitives (Fork/Interrupt/Race/All/Ref/SyncRef/SubRef/Deferred/Latch/Sem/PSEM/Queue/PubSub/Watch/Reactivity)"
                (coalton:coalton (effect-tests-ct:test-concurrency-primitives)))
  (%assert-test "5. Pull-based Streams & Sinks"
                (coalton:coalton (effect-tests-ct:test-streams-and-sinks)))
  (%assert-test "6. ResourcePool, RequestResolver deduplication, & Scoped Layer DI"
                (coalton:coalton (effect-tests-ct:test-pool-resolver-layer)))
  (%assert-test "7. Schema refinements, structured SchemaIssue paths, strict parse-i64, & RFC 8259 JSON parser"
                (coalton:coalton (effect-tests-ct:test-schema-and-refinements)))
  (%assert-test "8. Live libmandrill_runtime + FiberScheduler + EventRing + 0-cap JsonWriter + Cache/clear + Clock UTC + Cron + CSPRNG + Metrics + 0-leak teardown"
                (coalton:call-coalton-function #'effect-tests-ct:test-live-runtime-integration
                                               *effect-test-budget*))
  (%assert-test "9. Negative Proof: effect-budget:verified-budget rejects underbudget at macroexpansion time"
                (test-compile-time-underbudget-rejection))
  (%assert-test "10. Negative Proof: Coalton 0.2 rejects missing HasSql capability on DefaultRuntimeEnv"
                (test-compile-time-missing-capability-rejection))
  (run-first-imposition-brackets-tests)
  (format t "=== Phase 3 `cl/effect` Test Suite: ALL 11 GROUPS PASSED ===~%")
  t)
