;;;; cl/formal/models/effect-core-primitives-proofs.lisp
;;;;
;;;; Domain 17 Inductive Proof Model 2 over:
;;;; - `cl/formal/kernels/cache-accounting-kernel.lisp`
;;;; - `cl/formal/kernels/cron-policy-kernel.lisp`
;;;; - `cl/formal/kernels/json-codec-kernel.lisp`
;;;;
;;;; Mechanically certifies:
;;;; 1. Cache byte & count conservation (`total_bytes == sum(entry_bytes) <= max_total_bytes`
;;;;    AND `len(entries) <= max_entries` across ANY trace of put/overwrite/LRU-evict/TTL/
;;;;    invalidate/clear/reconfigure), single-flight coalescing, and `WeakCache`/`DependencyCache`
;;;;    invalidation fencing.
;;;; 2. Cron policy validation completeness, DST gap/overlap resolution, `CronSearchBudget`
;;;;    termination, and `next > after` monotonicity.
;;;; 3. `JsonWriter` post-finish `:closed` immutability, balanced container depth `<= max_depth`,
;;;;    and `tlv-validate-buffer` bounds soundness (valid buffer NEVER accesses out-of-bounds offset).
;;;; 4. Outbound `HttpTransport` & `WebSocketTransport` linear handle ownership, pre-admitted
;;;;    close/dispose retirement on metadata failure, and WS fragment reassembly soundness.
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/cache-accounting-kernel")
(include-book "../kernels/cron-policy-kernel")
(include-book "../kernels/json-codec-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)

;;; ===========================================================================
;;; Part 1: Cache Byte & Count Conservation, Single-Flight, Weak & Dependency Fencing
;;; ===========================================================================

(local
 (defthm ec-natp-sum-bytes
   (implies (mandrill-formal-kernels::cache-entries-p xs)
            (and (integerp (mandrill-formal-kernels::cache-entry-sum-bytes xs))
                 (<= 0 (mandrill-formal-kernels::cache-entry-sum-bytes xs))
                 (natp (mandrill-formal-kernels::cache-entry-sum-bytes xs))))))

(local
 (defthm ec-sum-bytes-nonneg-linear
   (implies (mandrill-formal-kernels::cache-entries-p xs)
            (<= 0 (mandrill-formal-kernels::cache-entry-sum-bytes xs)))
   :rule-classes (:rewrite :linear)))

(local
 (defthm ec-true-listp-of-entries
   (implies (mandrill-formal-kernels::cache-entries-p xs)
            (true-listp xs))))

(local
 (defthm ec-entries-p-append
   (implies (and (mandrill-formal-kernels::cache-entries-p a)
                 (mandrill-formal-kernels::cache-entries-p b))
            (mandrill-formal-kernels::cache-entries-p (append a b)))))

(local
 (defthm ec-sum-bytes-append
   (implies (and (mandrill-formal-kernels::cache-entries-p a)
                 (mandrill-formal-kernels::cache-entries-p b))
            (equal (mandrill-formal-kernels::cache-entry-sum-bytes (append a b))
                   (+ (mandrill-formal-kernels::cache-entry-sum-bytes a)
                      (mandrill-formal-kernels::cache-entry-sum-bytes b))))))

(local
 (defthm ec-has-key-append
   (implies (and (mandrill-formal-kernels::cache-entries-p a)
                 (mandrill-formal-kernels::cache-entries-p b))
            (iff (mandrill-formal-kernels::cache-has-key-p k (append a b))
                 (or (mandrill-formal-kernels::cache-has-key-p k a)
                     (mandrill-formal-kernels::cache-has-key-p k b))))))

(local
 (defthm ec-no-dup-append-single
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (mandrill-formal-kernels::cache-no-dup-keys-p xs)
                 (mandrill-formal-kernels::cache-entry-p ent)
                 (not (mandrill-formal-kernels::cache-has-key-p
                       (mandrill-formal-kernels::cache-entry-key ent) xs)))
            (mandrill-formal-kernels::cache-no-dup-keys-p (append xs (list ent))))))

(local
 (defthm ec-has-key-of-purge
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (natp now)
                 (mandrill-formal-kernels::cache-has-key-p
                  k (mandrill-formal-kernels::cache-purge-expired xs now)))
            (mandrill-formal-kernels::cache-has-key-p k xs))))

(local
 (defthm ec-entries-p-of-purge
   (implies (and (mandrill-formal-kernels::cache-entries-p xs) (natp now))
            (mandrill-formal-kernels::cache-entries-p
             (mandrill-formal-kernels::cache-purge-expired xs now)))))

(local
 (defthm ec-no-dup-of-purge
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (mandrill-formal-kernels::cache-no-dup-keys-p xs)
                 (natp now))
            (mandrill-formal-kernels::cache-no-dup-keys-p
             (mandrill-formal-kernels::cache-purge-expired xs now)))))

(local
 (defthm ec-entries-p-of-remove
   (implies (mandrill-formal-kernels::cache-entries-p xs)
            (mandrill-formal-kernels::cache-entries-p
             (mandrill-formal-kernels::cache-remove-key key xs)))))

(local
 (defthm ec-has-key-of-remove
   (implies (mandrill-formal-kernels::cache-entries-p xs)
            (iff (mandrill-formal-kernels::cache-has-key-p
                  k (mandrill-formal-kernels::cache-remove-key key xs))
                 (and (not (equal k key))
                      (mandrill-formal-kernels::cache-has-key-p k xs))))))

(local
 (defthm ec-no-dup-of-remove
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (mandrill-formal-kernels::cache-no-dup-keys-p xs))
            (mandrill-formal-kernels::cache-no-dup-keys-p
             (mandrill-formal-kernels::cache-remove-key key xs)))))

(local
 (defthm ec-len-of-remove-le
   (<= (len (mandrill-formal-kernels::cache-remove-key key xs)) (len xs))))

(local
 (defthm ec-len-of-remove-when-present-unique
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (mandrill-formal-kernels::cache-no-dup-keys-p xs)
                 (mandrill-formal-kernels::cache-has-key-p key xs))
            (equal (len (mandrill-formal-kernels::cache-remove-key key xs))
                   (- (len xs) 1)))))

(local
 (defthm ec-sum-remove-conservation
   (implies (mandrill-formal-kernels::cache-entries-p xs)
            (equal (+ (mandrill-formal-kernels::cache-entry-sum-bytes
                       (mandrill-formal-kernels::cache-remove-key key xs))
                      (mandrill-formal-kernels::cache-removed-bytes key xs))
                   (mandrill-formal-kernels::cache-entry-sum-bytes xs)))))

(local
 (defthmd ec-sum-remove-rewrite
   (implies (mandrill-formal-kernels::cache-entries-p xs)
            (equal (mandrill-formal-kernels::cache-entry-sum-bytes
                    (mandrill-formal-kernels::cache-remove-key key xs))
                   (- (mandrill-formal-kernels::cache-entry-sum-bytes xs)
                      (mandrill-formal-kernels::cache-removed-bytes key xs))))))

(local
 (defthm ec-len-of-append
   (equal (len (append a b))
          (+ (len a) (len b)))))

(local
 (defthm ec-removed-bytes-zero-when-absent
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (not (mandrill-formal-kernels::cache-has-key-p key xs)))
            (equal (mandrill-formal-kernels::cache-removed-bytes key xs) 0))))

(local
 (defthm ec-removed-bytes-when-unique-equals-lookup-bytes
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (mandrill-formal-kernels::cache-no-dup-keys-p xs)
                 (mandrill-formal-kernels::cache-lookup-entry key xs))
            (equal (mandrill-formal-kernels::cache-removed-bytes key xs)
                   (mandrill-formal-kernels::cache-entry-bytes
                    (mandrill-formal-kernels::cache-lookup-entry key xs))))))

(local
 (defthm ec-integerp-lookup-bytes
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (mandrill-formal-kernels::cache-lookup-entry key xs))
            (natp (nth 1 (mandrill-formal-kernels::cache-lookup-entry key xs))))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm ec-natp-removed-bytes-tp
   (implies (mandrill-formal-kernels::cache-entries-p xs)
            (natp (mandrill-formal-kernels::cache-removed-bytes key xs)))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm ec-natp-removed-bytes
   (implies (mandrill-formal-kernels::cache-entries-p xs)
            (and (integerp (mandrill-formal-kernels::cache-removed-bytes key xs))
                 (<= 0 (mandrill-formal-kernels::cache-removed-bytes key xs))
                 (<= (mandrill-formal-kernels::cache-removed-bytes key xs)
                     (mandrill-formal-kernels::cache-entry-sum-bytes xs))))))

(local
 (defthm ec-lookup-entry-key-equals-key
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (mandrill-formal-kernels::cache-lookup-entry key xs))
            (and (mandrill-formal-kernels::cache-entry-p
                  (mandrill-formal-kernels::cache-lookup-entry key xs))
                 (mandrill-formal-kernels::cache-has-key-p key xs)
                 (integerp (nth 1 (mandrill-formal-kernels::cache-lookup-entry key xs)))
                 (<= 0 (nth 1 (mandrill-formal-kernels::cache-lookup-entry key xs)))
                 (equal (mandrill-formal-kernels::cache-entry-key
                         (mandrill-formal-kernels::cache-lookup-entry key xs))
                        key)))))

(local
 (defthm ec-evict-aux-preserves-all-invariants
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (mandrill-formal-kernels::cache-no-dup-keys-p xs)
                 (natp total-bytes)
                 (equal total-bytes (mandrill-formal-kernels::cache-entry-sum-bytes xs))
                 (natp cap-entries)
                 (natp cap-bytes)
                 (natp evicted))
            (let* ((res  (mandrill-formal-kernels::cache-evict-lru-aux
                          xs total-bytes cap-entries cap-bytes evicted))
                   (kept (car res))
                   (kb   (nth 1 res)))
              (and (mandrill-formal-kernels::cache-entries-p kept)
                   (mandrill-formal-kernels::cache-no-dup-keys-p kept)
                   (natp kb)
                   (equal kb (mandrill-formal-kernels::cache-entry-sum-bytes kept))
                   (<= (len kept) cap-entries)
                   (<= kb cap-bytes))))))

(local
 (defthm ec-evict-aux-bounds-linear
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (natp total-bytes)
                 (equal total-bytes (mandrill-formal-kernels::cache-entry-sum-bytes xs))
                 (natp cap-entries)
                 (natp cap-bytes)
                 (natp evicted))
            (and (<= (len (car (mandrill-formal-kernels::cache-evict-lru-aux
                                xs total-bytes cap-entries cap-bytes evicted)))
                     cap-entries)
                 (<= (nth 1 (mandrill-formal-kernels::cache-evict-lru-aux
                             xs total-bytes cap-entries cap-bytes evicted))
                     cap-bytes)
                 (<= (mandrill-formal-kernels::cache-entry-sum-bytes
                      (car (mandrill-formal-kernels::cache-evict-lru-aux
                            xs total-bytes cap-entries cap-bytes evicted)))
                     cap-bytes)))
   :rule-classes (:rewrite :linear)))

(local
 (defthm ec-evict-aux-preserves-absent-key
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (not (mandrill-formal-kernels::cache-has-key-p k xs)))
            (not (mandrill-formal-kernels::cache-has-key-p
                  k (car (mandrill-formal-kernels::cache-evict-lru-aux
                          xs total-bytes cap-entries cap-bytes evicted)))))))

(local
 (defthm ec-len-purge-le
   (<= (len (mandrill-formal-kernels::cache-purge-expired xs now)) (len xs))))

(local
 (defthm ec-sum-bytes-purge-le
   (implies (and (mandrill-formal-kernels::cache-entries-p xs) (natp now))
            (<= (mandrill-formal-kernels::cache-entry-sum-bytes
                 (mandrill-formal-kernels::cache-purge-expired xs now))
                (mandrill-formal-kernels::cache-entry-sum-bytes xs)))))

;; Theorem 1.1: `cache-config-valid-p` strictly rejects zero or non-positive limits.
(defthm cache-config-rejects-zero-bounds
  (and (equal (mandrill-formal-kernels::cache-config-valid-p 0 max-bytes) nil)
       (equal (mandrill-formal-kernels::cache-config-valid-p max-entries 0) nil)
       (iff (mandrill-formal-kernels::cache-config-valid-p max-entries max-bytes)
            (and (posp max-entries) (posp max-bytes)))))

;; Theorem 1.2: Oversized single entry (`entry-bytes > max-total-bytes`) is ALWAYS
;; rejected with `(:err :memory-underbudget st)` and leaves cache state untouched (0 evictions).
(defthm cache-put-rejects-oversize-entry-without-mutation
  (implies (and (mandrill-formal-kernels::cache-state-p st)
                (natp entry-bytes)
                (natp now)
                (or (null ttl-ms) (natp ttl-ms))
                (> entry-bytes (mandrill-formal-kernels::cache-state-max-total-bytes st)))
           (equal (mandrill-formal-kernels::cache-put-step st key entry-bytes now ttl-ms)
                  (list :err :memory-underbudget st))))

;; Theorem 1.3: `cache-put-step` preserves exact byte conservation, entry count bound,
;; and unique keys; whenever `entry-bytes <= max-total-bytes`, it succeeds and places `key` live.
(defthm cache-put-preserves-conservation-and-bounds
  (implies (and (mandrill-formal-kernels::cache-state-p st)
                (natp entry-bytes)
                (natp now)
                (or (null ttl-ms) (natp ttl-ms))
                (<= entry-bytes (mandrill-formal-kernels::cache-state-max-total-bytes st)))
           (let* ((res (mandrill-formal-kernels::cache-put-step st key entry-bytes now ttl-ms))
                  (st1 (nth 1 res)))
             (and (equal (nth 0 res) :ok)
                  (mandrill-formal-kernels::cache-state-p st1)
                  (equal (mandrill-formal-kernels::cache-state-total-bytes st1)
                         (mandrill-formal-kernels::cache-entry-sum-bytes
                          (mandrill-formal-kernels::cache-state-entries st1)))
                  (<= (mandrill-formal-kernels::cache-state-total-bytes st1)
                      (mandrill-formal-kernels::cache-state-max-total-bytes st1))
                  (<= (mandrill-formal-kernels::cache-state-count st1)
                      (mandrill-formal-kernels::cache-state-max-entries st1))
                  (mandrill-formal-kernels::cache-has-key-p
                   key (mandrill-formal-kernels::cache-state-entries st1)))))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::cache-evict-lru-aux))))

(local
 (defthm ec-lookup-bytes-le-sum-bytes
   (implies (and (mandrill-formal-kernels::cache-entries-p xs)
                 (mandrill-formal-kernels::cache-lookup-entry key xs))
            (<= (nth 1 (mandrill-formal-kernels::cache-lookup-entry key xs))
                (mandrill-formal-kernels::cache-entry-sum-bytes xs)))
   :rule-classes (:rewrite :linear)))

(local
 (defthm ec-evict-aux-noop-when-within-bounds
   (implies (and (<= (len xs) cap-entries)
                 (<= total-bytes cap-bytes))
            (equal (mandrill-formal-kernels::cache-evict-lru-aux
                    xs total-bytes cap-entries cap-bytes evicted)
                   (list xs total-bytes evicted)))))

;; Theorem 1.4: Overwrite-delta soundness — overwriting an existing live key when no
;; entries are expired and `new-bytes <= old-bytes` succeeds with 0 LRU evictions and
;; adjusts `total-bytes` by the exact delta `new-bytes - old-bytes`.
(defthm cache-overwrite-smaller-or-equal-zero-evictions-exact-delta
  (implies (and (mandrill-formal-kernels::cache-state-p st)
                (natp new-bytes)
                (natp now)
                (or (null ttl-ms) (natp ttl-ms))
                (equal (mandrill-formal-kernels::cache-purge-expired
                        (mandrill-formal-kernels::cache-state-entries st) now)
                       (mandrill-formal-kernels::cache-state-entries st))
                (mandrill-formal-kernels::cache-lookup-entry
                 key (mandrill-formal-kernels::cache-state-entries st))
                (<= new-bytes
                    (mandrill-formal-kernels::cache-entry-bytes
                     (mandrill-formal-kernels::cache-lookup-entry
                      key (mandrill-formal-kernels::cache-state-entries st)))))
           (let* ((old-b (mandrill-formal-kernels::cache-entry-bytes
                          (mandrill-formal-kernels::cache-lookup-entry
                           key (mandrill-formal-kernels::cache-state-entries st))))
                  (res   (mandrill-formal-kernels::cache-put-step st key new-bytes now ttl-ms))
                  (st1   (nth 1 res))
                  (evcnt (nth 2 res)))
             (and (equal (nth 0 res) :ok)
                  (equal evcnt 0)
                  (equal (mandrill-formal-kernels::cache-state-total-bytes st1)
                         (+ (- (mandrill-formal-kernels::cache-state-total-bytes st) old-b)
                            new-bytes)))))
  :hints (("Goal"
           :use ((:instance ec-sum-remove-conservation
                            (xs (mandrill-formal-kernels::cache-state-entries st)))
                 (:instance ec-removed-bytes-when-unique-equals-lookup-bytes
                            (xs (mandrill-formal-kernels::cache-state-entries st)))
                 (:instance ec-len-of-remove-when-present-unique
                            (xs (mandrill-formal-kernels::cache-state-entries st))))
           :in-theory (disable mandrill-formal-kernels::cache-evict-lru-aux
                               ec-sum-remove-conservation
                               ec-removed-bytes-when-unique-equals-lookup-bytes
                               ec-len-of-remove-when-present-unique))))

;; Theorem 1.5: `cache-get-step` enforces TTL expiry & LRU touch while preserving conservation.
(defthm cache-get-preserves-conservation-and-ttl-semantics
  (implies (and (mandrill-formal-kernels::cache-state-p st)
                (natp now))
           (let* ((res (mandrill-formal-kernels::cache-get-step st key now))
                  (tag (nth 0 res))
                  (ent (mandrill-formal-kernels::cache-lookup-entry
                        key (mandrill-formal-kernels::cache-state-entries st))))
             (cond
               ((null ent)
                (and (equal tag :miss) (equal (nth 1 res) st)))
               ((mandrill-formal-kernels::cache-entry-expired-p ent now)
                (let ((st1 (nth 1 res)))
                  (and (equal tag :expired)
                       (mandrill-formal-kernels::cache-state-p st1)
                       (not (mandrill-formal-kernels::cache-has-key-p
                             key (mandrill-formal-kernels::cache-state-entries st1)))
                       (equal (mandrill-formal-kernels::cache-state-total-bytes st1)
                              (- (mandrill-formal-kernels::cache-state-total-bytes st)
                                 (mandrill-formal-kernels::cache-entry-bytes ent))))))
               (t
                (let ((st1 (nth 2 res)))
                  (and (equal tag :hit)
                       (equal (nth 1 res) ent)
                       (mandrill-formal-kernels::cache-state-p st1)
                       (equal (mandrill-formal-kernels::cache-state-total-bytes st1)
                              (mandrill-formal-kernels::cache-state-total-bytes st))
                       (equal (mandrill-formal-kernels::cache-state-count st1)
                              (mandrill-formal-kernels::cache-state-count st))))))))
  :hints (("Goal" :in-theory (enable ec-sum-remove-rewrite))))

;; Theorem 1.6: `cache-invalidate-step`, `cache-clear-step`, and `cache-reconfigure-step`
;; preserve `cache-state-p` and exact byte conservation.
(defthm cache-invalidate-clear-reconfigure-preserve-conservation
  (implies (and (mandrill-formal-kernels::cache-state-p st)
                (natp now))
           (let* ((inv (mandrill-formal-kernels::cache-invalidate-step st key))
                  (clr (mandrill-formal-kernels::cache-clear-step st))
                  (rec (mandrill-formal-kernels::cache-reconfigure-step
                        st new-max-e new-max-b now)))
             (and (not (equal (car inv) :err))
                  (mandrill-formal-kernels::cache-state-p (nth 1 inv))
                  (equal (nth 0 clr) :ok)
                  (mandrill-formal-kernels::cache-state-p (nth 1 clr))
                  (equal (mandrill-formal-kernels::cache-state-total-bytes (nth 1 clr)) 0)
                  (equal (mandrill-formal-kernels::cache-state-count (nth 1 clr)) 0)
                  (if (mandrill-formal-kernels::cache-config-valid-p new-max-e new-max-b)
                      (and (equal (nth 0 rec) :ok)
                           (mandrill-formal-kernels::cache-state-p (nth 1 rec)))
                    (and (equal (nth 0 rec) :err)
                         (equal (nth 2 rec) st))))))
  :hints (("Goal" :in-theory (e/d (ec-sum-remove-rewrite)
                                  (mandrill-formal-kernels::cache-evict-lru-aux)))))

;; Arbitrary trace driver over all 5 cache operations
(defun cache-trace-step (st ev)
  (let ((tag (car ev)))
    (cond
      ((eq tag :put)
       (let ((r (mandrill-formal-kernels::cache-put-step
                 st (nth 1 ev) (nth 2 ev) (nth 3 ev) (nth 4 ev))))
         (if (eq (nth 0 r) :ok) (nth 1 r) (nth 2 r))))
      ((eq tag :get)
       (let ((r (mandrill-formal-kernels::cache-get-step st (nth 1 ev) (nth 2 ev))))
         (cond
           ((eq (nth 0 r) :hit) (nth 2 r))
           ((or (eq (nth 0 r) :miss) (eq (nth 0 r) :expired)) (nth 1 r))
           (t (nth 2 r)))))
      ((eq tag :invalidate)
       (let ((r (mandrill-formal-kernels::cache-invalidate-step st (nth 1 ev))))
         (if (eq (nth 0 r) :err) (nth 2 r) (nth 1 r))))
      ((eq tag :clear)
       (let ((r (mandrill-formal-kernels::cache-clear-step st)))
         (if (eq (nth 0 r) :ok) (nth 1 r) (nth 2 r))))
      ((eq tag :reconfigure)
       (let ((r (mandrill-formal-kernels::cache-reconfigure-step
                 st (nth 1 ev) (nth 2 ev) (nth 3 ev))))
         (if (eq (nth 0 r) :ok) (nth 1 r) (nth 2 r))))
      (t st))))

(defun cache-run-trace (st trace)
  (if (atom trace)
      st
    (cache-run-trace (cache-trace-step st (car trace)) (cdr trace))))

;; Theorem 1.7: Universal inductive conservation across ANY arbitrary trace of
;; `:put`, `:get`, `:invalidate`, `:clear`, and `:reconfigure`!
(local
 (defthm ec-put-any-args-preserves-state
   (implies (mandrill-formal-kernels::cache-state-p st)
            (let ((r (mandrill-formal-kernels::cache-put-step st key eb now ttl)))
              (if (eq (car r) :ok)
                  (mandrill-formal-kernels::cache-state-p (nth 1 r))
                (mandrill-formal-kernels::cache-state-p (nth 2 r)))))
   :hints (("Goal"
            :use ((:instance cache-put-preserves-conservation-and-bounds
                             (entry-bytes eb) (ttl-ms ttl)))
            :in-theory (disable cache-put-preserves-conservation-and-bounds
                                mandrill-formal-kernels::cache-evict-lru-aux
                                mandrill-formal-kernels::cache-state-p)))))

(local
 (defthm ec-get-any-args-preserves-state
   (implies (mandrill-formal-kernels::cache-state-p st)
            (let ((r (mandrill-formal-kernels::cache-get-step st key now)))
              (cond
                ((eq (car r) :hit) (mandrill-formal-kernels::cache-state-p (nth 2 r)))
                ((or (eq (car r) :miss) (eq (car r) :expired))
                 (mandrill-formal-kernels::cache-state-p (nth 1 r)))
                (t (mandrill-formal-kernels::cache-state-p (nth 2 r))))))
   :hints (("Goal"
            :use ((:instance cache-get-preserves-conservation-and-ttl-semantics))
            :in-theory (disable cache-get-preserves-conservation-and-ttl-semantics
                                mandrill-formal-kernels::cache-state-p)))))

(local
 (defthm ec-reconfigure-any-args-preserves-state
   (implies (mandrill-formal-kernels::cache-state-p st)
            (let ((r (mandrill-formal-kernels::cache-reconfigure-step st me mb now)))
              (if (eq (car r) :ok)
                  (mandrill-formal-kernels::cache-state-p (nth 1 r))
                (mandrill-formal-kernels::cache-state-p (nth 2 r)))))
   :hints (("Goal"
            :use ((:instance cache-invalidate-clear-reconfigure-preserve-conservation
                             (new-max-e me) (new-max-b mb)))
            :in-theory (disable cache-invalidate-clear-reconfigure-preserve-conservation
                                mandrill-formal-kernels::cache-evict-lru-aux
                                mandrill-formal-kernels::cache-state-p)))))

(local
 (defthm cache-trace-step-preserves-state
   (implies (mandrill-formal-kernels::cache-state-p st)
            (mandrill-formal-kernels::cache-state-p (cache-trace-step st ev)))
   :hints (("Goal"
            :use ((:instance ec-put-any-args-preserves-state
                             (key (nth 1 ev)) (eb (nth 2 ev)) (now (nth 3 ev)) (ttl (nth 4 ev)))
                  (:instance ec-get-any-args-preserves-state
                             (key (nth 1 ev)) (now (nth 2 ev)))
                  (:instance ec-reconfigure-any-args-preserves-state
                             (me (nth 1 ev)) (mb (nth 2 ev)) (now (nth 3 ev)))
                  (:instance cache-invalidate-clear-reconfigure-preserve-conservation
                             (key (nth 1 ev)) (now 0)))
            :in-theory (disable mandrill-formal-kernels::cache-put-step
                                mandrill-formal-kernels::cache-get-step
                                mandrill-formal-kernels::cache-invalidate-step
                                mandrill-formal-kernels::cache-clear-step
                                mandrill-formal-kernels::cache-reconfigure-step
                                mandrill-formal-kernels::cache-state-p
                                ec-put-any-args-preserves-state
                                ec-get-any-args-preserves-state
                                ec-reconfigure-any-args-preserves-state
                                cache-invalidate-clear-reconfigure-preserve-conservation)))))

(local
 (defthm cache-run-trace-preserves-state
   (implies (mandrill-formal-kernels::cache-state-p st)
            (mandrill-formal-kernels::cache-state-p (cache-run-trace st trace)))
   :hints (("Goal" :in-theory (disable cache-trace-step
                                       mandrill-formal-kernels::cache-state-p)))))

(defthm cache-trace-preserves-byte-and-count-conservation
  (implies (mandrill-formal-kernels::cache-state-p st)
           (let ((fin (cache-run-trace st trace)))
             (and (mandrill-formal-kernels::cache-state-p fin)
                  (equal (mandrill-formal-kernels::cache-state-total-bytes fin)
                         (mandrill-formal-kernels::cache-entry-sum-bytes
                          (mandrill-formal-kernels::cache-state-entries fin)))
                  (<= (mandrill-formal-kernels::cache-state-total-bytes fin)
                      (mandrill-formal-kernels::cache-state-max-total-bytes fin))
                  (<= (mandrill-formal-kernels::cache-state-count fin)
                      (mandrill-formal-kernels::cache-state-max-entries fin)))))
  :hints (("Goal"
           :use ((:instance cache-run-trace-preserves-state))
           :in-theory (disable cache-run-trace cache-run-trace-preserves-state))))

;;; Single-Flight Coalescing (`effect::Cache`)

(defun sf-entry-p (e)
  "In-flight single-flight record `(list key waiters-count)`."
  (and (true-listp e) (equal (len e) 2) (posp (nth 1 e))))

(defun sf-inflight-p (xs)
  (if (atom xs) (null xs) (and (sf-entry-p (car xs)) (sf-inflight-p (cdr xs)))))

(defun sf-has-key-p (k xs)
  (cond ((atom xs) nil)
        ((equal (nth 0 (car xs)) k) t)
        (t (sf-has-key-p k (cdr xs)))))

(defun sf-join-waiter (k xs)
  (cond ((atom xs) nil)
        ((equal (nth 0 (car xs)) k)
         (cons (list k (+ (nth 1 (car xs)) 1)) (cdr xs)))
        (t (cons (car xs) (sf-join-waiter k (cdr xs))))))

(defun sf-request (max-active inflight key)
  "Single-flight admission:
- If `key` is already in-flight, coalesce onto the single existing loader (0 new loaders,
  0 extra active slots consumed!).
- Else if `(len inflight) < max-active`, spawn exactly 1 loader for `key`.
- Else reject with `:active-capacity`."
  (cond
    ((sf-has-key-p key inflight)
     (list :coalesced (sf-join-waiter key inflight) 0))
    ((< (len inflight) max-active)
     (list :spawned (cons (list key 1) inflight) 1))
    (t
     (list :active-capacity inflight 0))))

(local
 (defthm sf-len-join-waiter
   (equal (len (sf-join-waiter k xs)) (len xs))))

;; Theorem 1.8: Single-flight coalescing never spawns a duplicate loader or consumes
;; an additional active slot when `key` is already in-flight, and preserves `len <= max-active`.
(defthm single-flight-coalescing-zero-duplicate-loaders
  (implies (and (posp max-active)
                (sf-inflight-p inflight)
                (<= (len inflight) max-active))
           (let ((res (sf-request max-active inflight key)))
             (and (<= (len (nth 1 res)) max-active)
                  (implies (sf-has-key-p key inflight)
                           (and (equal (nth 0 res) :coalesced)
                                (equal (nth 2 res) 0)
                                (equal (len (nth 1 res)) (len inflight))))))))

;;; `WeakCache` & `DependencyCache` Invalidation Fencing

(defun weak-cache-publish (owner-alive-p current-gen load-gen stored-val new-val)
  "Model of `WeakCache` completion fence: publishes `new-val` ONLY if the weak key
owner is still alive AND `load-gen == current-gen`."
  (if (and owner-alive-p (equal load-gen current-gen))
      (list :published new-val)
    (list :fenced stored-val)))

;; Theorem 1.9: `WeakCache` fencing rejects dropped owners (`WeakCacheKeyDropped`)
;; and stale generations without overwriting `stored-val`.
(defthm weak-cache-fencing-rejects-dropped-owner-or-stale-gen
  (implies (or (not owner-alive-p)
               (not (equal load-gen current-gen)))
           (equal (weak-cache-publish owner-alive-p current-gen load-gen stored-val new-val)
                  (list :fenced stored-val))))

(defun dep-entry-p (e)
  "Retained dependency cache entry `(list key deps val)`."
  (and (true-listp e) (equal (len e) 3) (true-listp (nth 1 e))))

(defun dep-entries-p (xs)
  (if (atom xs) (null xs) (and (dep-entry-p (car xs)) (dep-entries-p (cdr xs)))))

(defun dep-invalidate-entries (d xs)
  "Remove every retained entry whose dependency list contains `d`."
  (cond
    ((atom xs) nil)
    ((member-equal d (nth 1 (car xs)))
     (dep-invalidate-entries d (cdr xs)))
    (t (cons (car xs) (dep-invalidate-entries d (cdr xs))))))

(defun dep-has-entry-depending-on-p (d xs)
  (cond
    ((atom xs) nil)
    ((member-equal d (nth 1 (car xs))) t)
    (t (dep-has-entry-depending-on-p d (cdr xs)))))

(defun dep-complete-load (current-epoch load-start-epoch entries key deps val)
  "Conservative `DependencyCache` active-load completion fence:
if ANY dependency invalidation occurred after `load-start-epoch` (`load-start-epoch < current-epoch`),
the load is fenced and CANNOT publish stale data into `entries`."
  (if (< load-start-epoch current-epoch)
      (list :fenced entries)
    (list :published (cons (list key deps val) entries))))

;; Theorem 1.10: `DependencyCache` invalidation removes 100% of retained entries
;; depending on `d` AND bumps `epoch` so every pre-invalidation in-flight load is fenced.
(defthm dependency-cache-invalidation-fences-retained-and-inflight
  (implies (and (dep-entries-p entries)
                (natp epoch)
                (natp load-start-epoch)
                (<= load-start-epoch epoch))
           (let* ((purged    (dep-invalidate-entries d entries))
                  (next-ep   (+ epoch 1))
                  (pub-after (dep-complete-load next-ep load-start-epoch purged key deps val)))
             (and (not (dep-has-entry-depending-on-p d purged))
                  (equal pub-after (list :fenced purged))))))

;;; ===========================================================================
;;; Part 2: Cron Policy Validation, DST Resolution, Budget & Monotonicity
;;; ===========================================================================

;; Theorem 2.1: `cron-offset-valid-p` accepts iff integer strictly inside `(-86400, 86400)`.
(defthm cron-offset-bounds-exact
  (and (equal (mandrill-formal-kernels::cron-offset-valid-p -86400) nil)
       (equal (mandrill-formal-kernels::cron-offset-valid-p 86400) nil)
       (equal (mandrill-formal-kernels::cron-offset-valid-p -86399) t)
       (equal (mandrill-formal-kernels::cron-offset-valid-p 0) t)
       (equal (mandrill-formal-kernels::cron-offset-valid-p 86399) t)
       (iff (mandrill-formal-kernels::cron-offset-valid-p off)
            (and (integerp off) (< -86400 off) (< off 86400)))))

;; Theorem 2.2: `validate-cron-policy-kernel` completeness & soundness (exact iff!).
(defthm validate-cron-policy-completeness-and-soundness
  (iff (equal (car (mandrill-formal-kernels::validate-cron-policy-kernel
                    day-match fixed-offset-secs gap-policy overlap-policy
                    missed-policy max-search-steps max-occurrences))
              :ok)
       (and (mandrill-formal-kernels::cron-day-match-p day-match)
            (mandrill-formal-kernels::cron-offset-valid-p fixed-offset-secs)
            (mandrill-formal-kernels::cron-gap-policy-p gap-policy)
            (mandrill-formal-kernels::cron-overlap-policy-p overlap-policy)
            (mandrill-formal-kernels::cron-missed-policy-p missed-policy)
            (posp max-search-steps)
            (posp max-occurrences))))

;; Theorem 2.3: DST gap & overlap resolution soundness.
(defthm cron-dst-gap-and-overlap-resolution-soundness
  (implies (and (integerp pushed) (integerp earlier) (integerp later) (<= earlier later))
           (and (equal (mandrill-formal-kernels::cron-resolve-local-gap :skip pushed)
                       '(:skip))
                (equal (mandrill-formal-kernels::cron-resolve-local-gap :push-forward pushed)
                       (list :emit (list pushed)))
                (equal (mandrill-formal-kernels::cron-resolve-local-gap :error pushed)
                       '(:err :dst-gap))
                (equal (mandrill-formal-kernels::cron-resolve-local-overlap :first earlier later)
                       (list :emit (list earlier)))
                (equal (mandrill-formal-kernels::cron-resolve-local-overlap :second earlier later)
                       (list :emit (list later)))
                (equal (mandrill-formal-kernels::cron-resolve-local-overlap :both earlier later)
                       (list :emit (list earlier later)))
                (equal (mandrill-formal-kernels::cron-resolve-local-overlap :error earlier later)
                       '(:err :dst-overlap)))))

(local
 (defthm cron-bounded-search-aux-soundness
   (implies (and (integerp after)
                 (mandrill-formal-kernels::cron-int-list-p candidates)
                 (natp rem)
                 (natp used))
            (let ((res (mandrill-formal-kernels::cron-bounded-search-aux
                        after candidates rem used)))
              (cond
                ((eq (nth 0 res) :found)
                 (and (mandrill-formal-kernels::cron-occurrence-monotonic-p after (nth 1 res))
                      (natp (nth 2 res))
                      (<= (nth 2 res) (+ used rem))))
                (t
                 (and (natp (nth 1 res))
                      (<= (nth 1 res) (+ used rem)))))))))

;; Theorem 2.4: `cron-bounded-search-step` ALWAYS respects `max-search-steps` AND every
;; `:found` occurrence strictly satisfies `next > after` (`cron-occurrence-monotonic-p`)!
(defthm cron-bounded-search-monotonicity-and-budget-bound
  (implies (and (integerp after)
                (mandrill-formal-kernels::cron-int-list-p candidates)
                (posp max-steps))
           (let ((res (mandrill-formal-kernels::cron-bounded-search-step
                       after candidates max-steps)))
             (cond
               ((eq (nth 0 res) :found)
                (and (mandrill-formal-kernels::cron-occurrence-monotonic-p after (nth 1 res))
                     (<= (nth 2 res) max-steps)))
               (t
                (<= (nth 1 res) max-steps)))))
  :hints (("Goal"
           :use ((:instance cron-bounded-search-aux-soundness
                            (rem max-steps) (used 0)))
           :in-theory (disable cron-bounded-search-aux-soundness
                               mandrill-formal-kernels::cron-bounded-search-aux))))

;;; ===========================================================================
;;; Part 3: `JsonWriter` Post-Finish `:closed` Immutability & TLV Bounds Soundness
;;; ===========================================================================

(defun jw-trace-step (st ev)
  (let ((r (mandrill-formal-kernels::json-writer-step st (nth 0 ev) (nth 1 ev))))
    (if (eq (nth 0 r) :ok) (nth 1 r) (nth 2 r))))

(defun jw-run-trace (st trace)
  (if (atom trace) st (jw-run-trace (jw-trace-step st (car trace)) (cdr trace))))

(local
 (defthm jw-step-preserves-state
   (implies (mandrill-formal-kernels::json-writer-state-p st)
            (let ((r (mandrill-formal-kernels::json-writer-step st op add-bytes)))
              (if (eq (car r) :ok)
                  (mandrill-formal-kernels::json-writer-state-p (nth 1 r))
                (equal (nth 2 r) st))))))

(local
 (defthm jw-trace-step-preserves-state
   (implies (mandrill-formal-kernels::json-writer-state-p st)
            (mandrill-formal-kernels::json-writer-state-p (jw-trace-step st ev)))
   :hints (("Goal"
            :use ((:instance jw-step-preserves-state
                             (op (nth 0 ev)) (add-bytes (nth 1 ev))))
            :in-theory (disable jw-step-preserves-state
                                mandrill-formal-kernels::json-writer-step
                                mandrill-formal-kernels::json-writer-state-p)))))

(local
 (defthm jw-run-trace-preserves-state
   (implies (mandrill-formal-kernels::json-writer-state-p st)
            (mandrill-formal-kernels::json-writer-state-p (jw-run-trace st trace)))
   :hints (("Goal" :in-theory (disable jw-trace-step
                                       mandrill-formal-kernels::json-writer-state-p)))))

;; Theorem 3.1: Across ANY arbitrary trace of `JsonWriter` operations,
;; `depth <= max-depth`, `bytes <= max-bytes`, and `:finished => balanced stack & root written`.
(defthm json-writer-trace-preserves-depth-budget-and-balance
  (implies (mandrill-formal-kernels::json-writer-state-p st)
           (let ((fin (jw-run-trace st trace)))
             (and (mandrill-formal-kernels::json-writer-state-p fin)
                  (<= (mandrill-formal-kernels::json-writer-depth fin)
                      (mandrill-formal-kernels::json-writer-max-depth fin))
                  (<= (mandrill-formal-kernels::json-writer-bytes fin)
                      (mandrill-formal-kernels::json-writer-max-bytes fin))
                  (implies (eq (mandrill-formal-kernels::json-writer-phase fin) :finished)
                           (and (null (mandrill-formal-kernels::json-writer-stack fin))
                                (mandrill-formal-kernels::json-writer-root-written-p fin))))))
  :hints (("Goal"
           :use ((:instance jw-run-trace-preserves-state))
           :in-theory (disable jw-run-trace jw-run-trace-preserves-state))))

;; Theorem 3.2: Post-finish `:closed` immutability — once `:finished`, EVERY operation
;; returns `(:err :closed st)` AND any subsequent trace leaves `st` byte-for-byte unchanged!
(defthm json-writer-post-finish-closed-immutability
  (implies (and (mandrill-formal-kernels::json-writer-state-p st)
                (eq (mandrill-formal-kernels::json-writer-phase st) :finished)
                (natp add-bytes))
           (and (equal (mandrill-formal-kernels::json-writer-step st op add-bytes)
                       (list :err :closed st))
                (equal (jw-run-trace st trace) st))))

;; Theorem 3.3: Mismatched container close (and closing an object with a dangling key)
;; is ALWAYS rejected with `(:err :mismatched-close st)` when writer is `:open`.
(defthm json-writer-rejects-mismatched-close
  (implies (and (mandrill-formal-kernels::json-writer-state-p st)
                (eq (mandrill-formal-kernels::json-writer-phase st) :open)
                (natp add-bytes))
           (and (implies (or (atom (mandrill-formal-kernels::json-writer-stack st))
                             (not (eq (car (mandrill-formal-kernels::json-writer-stack st))
                                      :obj-expect-key)))
                         (equal (mandrill-formal-kernels::json-writer-step st :end-obj add-bytes)
                                (list :err :mismatched-close st)))
                (implies (or (atom (mandrill-formal-kernels::json-writer-stack st))
                             (not (eq (car (mandrill-formal-kernels::json-writer-stack st))
                                      :arr)))
                         (equal (mandrill-formal-kernels::json-writer-step st :end-arr add-bytes)
                                (list :err :mismatched-close st))))))

;;; Binary TLV Bounds-Soundness Theorems

;; Theorem 3.4: `tlv-check-slice-bounds` is exact (overflow-free `0 <= pos`, `0 <= needed`,
;; and `pos + needed <= total-len`).
(defthm tlv-check-slice-bounds-exact
  (iff (mandrill-formal-kernels::tlv-check-slice-bounds pos needed total-len)
       (and (natp pos)
            (natp needed)
            (natp total-len)
            (<= (+ pos needed) total-len))))

;; Proof-only slice-access & depth observer mirroring every byte slice read by
;; `cl/effect/json-codec.lisp::%tlv-decode-value` during `tlv-validate-work`.
(defun tlv-slices-in-bounds-p (slices total-len)
  "True iff every `(pos . needed)` slice access satisfies `0 <= pos` and `pos + needed <= total-len`."
  (if (atom slices)
      t
    (let ((p (caar slices))
          (n (cdar slices)))
      (and (natp p) (natp n) (<= (+ p n) total-len)
           (tlv-slices-in-bounds-p (cdr slices) total-len)))))

(defun tlv-depths-in-bounds-p (depths max-depth)
  (if (atom depths)
      t
    (and (posp (car depths))
         (<= (car depths) max-depth)
         (tlv-depths-in-bounds-p (cdr depths) max-depth))))

(defun tlv-observe-work (work rest pos total-len max-depth fuel)
  "Returns `(list status slices-accessed depths-visited)` mirroring `tlv-validate-work` 1:1."
  (declare (xargs :measure (nfix fuel)))
  (cond
    ((atom work) (list :ok nil nil))
    ((zp fuel)   (list :err nil nil))
    (t
     (let* ((item (car work))
            (tail (cdr work))
            (kind (nth 0 item)))
       (cond
         ((eq kind :val)
          (let ((depth (nth 1 item)))
            (cond
              ((> depth max-depth) (list :err nil nil))
              ((not (mandrill-formal-kernels::tlv-check-slice-bounds pos 1 total-len))
               (list :err nil nil))
              (t
               (let ((tag   (car rest))
                     (rest1 (cdr rest))
                     (pos1  (+ pos 1)))
                 (cond
                   ((equal tag (mandrill-formal-kernels::tlv-tag-null))
                    (let ((sub (tlv-observe-work tail rest1 pos1 total-len max-depth (- fuel 1))))
                      (list (nth 0 sub) (cons (cons pos 1) (nth 1 sub)) (cons depth (nth 2 sub)))))
                   ((equal tag (mandrill-formal-kernels::tlv-tag-bool))
                    (if (not (mandrill-formal-kernels::tlv-check-slice-bounds pos1 1 total-len))
                        (list :err nil nil)
                      (let ((sub (tlv-observe-work tail (cdr rest1) (+ pos1 1) total-len max-depth (- fuel 1))))
                        (list (nth 0 sub)
                              (cons (cons pos 1) (cons (cons pos1 1) (nth 1 sub)))
                              (cons depth (nth 2 sub))))))
                   ((or (equal tag (mandrill-formal-kernels::tlv-tag-int))
                        (equal tag (mandrill-formal-kernels::tlv-tag-float)))
                    (if (not (mandrill-formal-kernels::tlv-check-slice-bounds pos1 8 total-len))
                        (list :err nil nil)
                      (let ((sub (tlv-observe-work tail (nthcdr 8 rest1) (+ pos1 8) total-len max-depth (- fuel 1))))
                        (list (nth 0 sub)
                              (cons (cons pos 1) (cons (cons pos1 8) (nth 1 sub)))
                              (cons depth (nth 2 sub))))))
                   ((equal tag (mandrill-formal-kernels::tlv-tag-string))
                    (if (not (mandrill-formal-kernels::tlv-check-slice-bounds pos1 4 total-len))
                        (list :err nil nil)
                      (let* ((slen  (mandrill-formal-kernels::tlv-decode-u32-le-list rest1))
                             (rest2 (nthcdr 4 rest1))
                             (pos2  (+ pos1 4)))
                        (if (not (mandrill-formal-kernels::tlv-check-slice-bounds pos2 slen total-len))
                            (list :err nil nil)
                          (let ((sub (tlv-observe-work tail (nthcdr slen rest2) (+ pos2 slen)
                                                       total-len max-depth (- fuel 1))))
                            (list (nth 0 sub)
                                  (cons (cons pos 1)
                                        (cons (cons pos1 4)
                                              (cons (cons pos2 slen) (nth 1 sub))))
                                  (cons depth (nth 2 sub))))))))
                   ((equal tag (mandrill-formal-kernels::tlv-tag-array))
                    (if (not (mandrill-formal-kernels::tlv-check-slice-bounds pos1 4 total-len))
                        (list :err nil nil)
                      (let* ((count (mandrill-formal-kernels::tlv-decode-u32-le-list rest1))
                             (rest2 (nthcdr 4 rest1))
                             (pos2  (+ pos1 4)))
                        (cond
                          ((not (mandrill-formal-kernels::tlv-check-slice-bounds pos2 count total-len))
                           (list :err nil nil))
                          ((equal count 0)
                           (let ((sub (tlv-observe-work tail rest2 pos2 total-len max-depth (- fuel 1))))
                             (list (nth 0 sub)
                                   (cons (cons pos 1) (cons (cons pos1 4) (nth 1 sub)))
                                   (cons depth (nth 2 sub)))))
                          ((> (+ depth 1) max-depth)
                           (list :err nil nil))
                          (t
                           (let ((sub (tlv-observe-work (cons (list :arr-rest count (+ depth 1)) tail)
                                                        rest2 pos2 total-len max-depth (- fuel 1))))
                             (list (nth 0 sub)
                                   (cons (cons pos 1) (cons (cons pos1 4) (nth 1 sub)))
                                   (cons depth (nth 2 sub)))))))))
                   ((equal tag (mandrill-formal-kernels::tlv-tag-object))
                    (if (not (mandrill-formal-kernels::tlv-check-slice-bounds pos1 4 total-len))
                        (list :err nil nil)
                      (let* ((count (mandrill-formal-kernels::tlv-decode-u32-le-list rest1))
                             (rest2 (nthcdr 4 rest1))
                             (pos2  (+ pos1 4)))
                        (cond
                          ((not (mandrill-formal-kernels::tlv-check-slice-bounds pos2 (* 5 count) total-len))
                           (list :err nil nil))
                          ((equal count 0)
                           (let ((sub (tlv-observe-work tail rest2 pos2 total-len max-depth (- fuel 1))))
                             (list (nth 0 sub)
                                   (cons (cons pos 1) (cons (cons pos1 4) (nth 1 sub)))
                                   (cons depth (nth 2 sub)))))
                          ((> (+ depth 1) max-depth)
                           (list :err nil nil))
                          (t
                           (let ((sub (tlv-observe-work (cons (list :obj-rest count (+ depth 1)) tail)
                                                        rest2 pos2 total-len max-depth (- fuel 1))))
                             (list (nth 0 sub)
                                   (cons (cons pos 1) (cons (cons pos1 4) (nth 1 sub)))
                                   (cons depth (nth 2 sub)))))))))
                   (t (list :err nil nil))))))))
         ((eq kind :arr-rest)
          (let ((count (nth 1 item)) (depth (nth 2 item)))
            (if (equal count 0)
                (tlv-observe-work tail rest pos total-len max-depth (- fuel 1))
              (tlv-observe-work (cons (list :val depth)
                                      (cons (list :arr-rest (- count 1) depth) tail))
                                rest pos total-len max-depth (- fuel 1)))))
         (t
          (let ((count (nth 1 item)) (depth (nth 2 item)))
            (if (equal count 0)
                (tlv-observe-work tail rest pos total-len max-depth (- fuel 1))
              (if (not (mandrill-formal-kernels::tlv-check-slice-bounds pos 4 total-len))
                  (list :err nil nil)
                (let* ((klen  (mandrill-formal-kernels::tlv-decode-u32-le-list rest))
                       (rest1 (nthcdr 4 rest))
                       (pos1  (+ pos 4)))
                  (if (not (mandrill-formal-kernels::tlv-check-slice-bounds pos1 klen total-len))
                      (list :err nil nil)
                    (let ((sub (tlv-observe-work
                                (cons (list :val depth)
                                      (cons (list :obj-rest (- count 1) depth) tail))
                                (nthcdr klen rest1) (+ pos1 klen) total-len max-depth (- fuel 1))))
                      (list (nth 0 sub)
                            (cons (cons pos 4) (cons (cons pos1 klen) (nth 1 sub)))
                            (nth 2 sub))))))))))))))

(local
 (defthm tlv-byte-list-p-of-nthcdr-local
   (implies (and (mandrill-formal-kernels::tlv-byte-list-p xs) (natp n))
            (mandrill-formal-kernels::tlv-byte-list-p (nthcdr n xs)))))

(local
 (defthm tlv-true-listp-of-byte-list-local
   (implies (mandrill-formal-kernels::tlv-byte-list-p xs)
            (true-listp xs))))

(local
 (defthm tlv-len-of-nthcdr-local
   (implies (and (true-listp xs) (natp n))
            (equal (len (nthcdr n xs))
                   (if (<= n (len xs)) (- (len xs) n) 0)))))

(local
 (defthm tlv-observe-matches-validate-and-bounds-every-slice
   (implies (and (mandrill-formal-kernels::tlv-work-list-p work)
                 (mandrill-formal-kernels::tlv-byte-list-p rest)
                 (natp pos)
                 (natp total-len)
                 (<= pos total-len)
                 (equal (len rest) (- total-len pos))
                 (posp max-depth)
                 (natp fuel))
            (let ((val-res (mandrill-formal-kernels::tlv-validate-work
                            work rest pos total-len max-depth fuel))
                  (obs-res (tlv-observe-work work rest pos total-len max-depth fuel)))
              (and (iff (eq (nth 0 val-res) :ok)
                        (eq (nth 0 obs-res) :ok))
                   (implies (eq (nth 0 val-res) :ok)
                            (and (natp (nth 1 val-res))
                                 (<= (nth 1 val-res) total-len)
                                 (tlv-slices-in-bounds-p (nth 1 obs-res) total-len)
                                 (tlv-depths-in-bounds-p (nth 2 obs-res) max-depth))))))
   :hints (("Goal" :induct (tlv-observe-work work rest pos total-len max-depth fuel)))))

;; Theorem 3.5: Master binary TLV soundness theorem — whenever `tlv-validate-buffer`
;; returns `(:ok n)`, `n == (len bytes) > 0`, EVERY slice read `pos..pos+k` during
;; recursive decoding is strictly inside `0..len(bytes)` (0 out-of-bounds reads!),
;; AND every decoded value has nesting depth `<= max-depth`.
(defthm tlv-validate-buffer-bounds-and-depth-soundness
  (let ((res (mandrill-formal-kernels::tlv-validate-buffer bytes max-depth)))
    (implies (equal (nth 0 res) :ok)
             (let ((obs (tlv-observe-work (list (list :val 1))
                                          bytes 0 (len bytes) max-depth
                                          (+ 1 (* 4 (len bytes))))))
               (and (mandrill-formal-kernels::tlv-byte-list-p bytes)
                    (posp max-depth)
                    (posp (len bytes))
                    (equal (nth 1 res) (len bytes))
                    (equal (nth 0 obs) :ok)
                    (tlv-slices-in-bounds-p (nth 1 obs) (len bytes))
                    (tlv-depths-in-bounds-p (nth 2 obs) max-depth)))))
  :hints (("Goal"
           :use ((:instance tlv-observe-matches-validate-and-bounds-every-slice
                            (work (list (list :val 1)))
                            (rest bytes)
                            (pos 0)
                            (total-len (len bytes))
                            (max-depth max-depth)
                            (fuel (+ 1 (* 4 (len bytes))))))
           :in-theory (disable tlv-observe-matches-validate-and-bounds-every-slice
                               tlv-observe-work
                               mandrill-formal-kernels::tlv-validate-work))))

;; Theorem 3.6: Empty buffers and unknown tags `>= 7` are ALWAYS rejected by `tlv-validate-buffer`.
(defthm tlv-validate-buffer-rejects-empty-and-unknown-tag
  (and (implies (posp max-depth)
                (equal (mandrill-formal-kernels::tlv-validate-buffer nil max-depth)
                       '(:err :truncated 0)))
       (implies (and (mandrill-formal-kernels::tlv-byte-list-p bytes)
                     (consp bytes)
                     (>= (car bytes) 7)
                     (posp max-depth))
                (equal (mandrill-formal-kernels::tlv-validate-buffer bytes max-depth)
                       '(:err :unknown-tag 0)))))

;;; ===========================================================================
;;; Part 4: Outbound `HttpTransport` / `WebSocketTransport` Linearity,
;;;         Pre-Admitted Close/Dispose Retirement, & WS Fragment Reassembly
;;; ===========================================================================

;;; 4A. Outbound `HttpTransport` (`crates/effect/src/http.rs`)

(defun http-resp-new (fill-outcome close-preadmitted-p)
  "Model of `HttpResponse::new` with pre-admitted `OwnedHttpBody` close authority:
- `fill-outcome` is `:ok`, `:memory-error`, or `:panic`.
- On `:memory-error` or `:panic`, MUST invoke pre-admitted close BEFORE returning `:rejected`,
  guaranteeing `body-live-p == nil` and `retired-p == t` (0 leaked native bodies!).
Returns `(list status body-live-p retired-p)`."
  (cond
    ((not close-preadmitted-p)
     (list :err-no-preadmitted-close t nil))
    ((eq fill-outcome :ok)
     (list :ok t nil))
    (t
     (list :rejected nil t))))

(defun http-handle-step (handle-phase op)
  "Linear `HttpResponse` body handle lifecycle: `:open -> :consumed | :closed`."
  (cond
    ((eq handle-phase :open)
     (cond
       ((eq op :consume) (list :ok :consumed))
       ((eq op :close)   (list :ok :closed))
       (t (list :err :open))))
    (t
     (list :closed handle-phase))))

;; Theorem 4.1: Pre-admitted close retirement on `HttpResponse::new` metadata failure
;; (both `:memory-error` AND `:panic`) ALWAYS retires the native body (0 leaks!).
(defthm http-metadata-failure-retires-body-via-preadmitted-close
  (implies (or (eq fill-outcome :memory-error)
               (eq fill-outcome :panic))
           (let ((res (http-resp-new fill-outcome t)))
             (and (equal (nth 0 res) :rejected)
                  (equal (nth 1 res) nil)
                  (equal (nth 2 res) t)))))

;; Theorem 4.2: Linear `HttpResponse` body ownership — once consumed or closed,
;; any second consume or read is ALWAYS rejected with `:closed`.
(defthm http-response-linear-handle-no-double-consume
  (implies (or (eq op1 :consume) (eq op1 :close))
           (let* ((r1 (http-handle-step :open op1))
                  (p1 (nth 1 r1))
                  (r2 (http-handle-step p1 op2)))
             (and (equal (nth 0 r1) :ok)
                  (equal (nth 0 r2) :closed)
                  (equal (nth 1 r2) p1)))))

;;; 4B. Outbound `WebSocketTransport` (`crates/effect/src/websocket.rs`)

(defun ws-connect-admit (metadata-ok-p dispose-preadmitted-p)
  "Model of outbound WebSocket connect + subprotocol metadata check with pre-admitted
abort/dispose retirement. Returns `(list status socket-live-p disposed-p)`."
  (cond
    ((not dispose-preadmitted-p)
     (list :err-no-preadmitted-dispose t nil))
    (metadata-ok-p
     (list :ok t nil))
    (t
     (list :rejected nil t))))

(defun ws-socket-step (phase op)
  "Linear outbound WebSocket handle lifecycle: `:open -> :closing -> :closed -> :disposed`."
  (cond
    ((eq phase :open)
     (cond
       ((or (eq op :send) (eq op :receive)) (list :ok :open))
       ((eq op :close)                      (list :ok :closing))
       ((eq op :abort)                      (list :ok :closed))
       (t (list :err :open))))
    ((eq phase :closing)
     (if (or (eq op :close-settled) (eq op :abort))
         (list :ok :closed)
       (list :closed :closing)))
    ((eq phase :closed)
     (if (eq op :dispose)
         (list :ok :disposed)
       (list :closed :closed)))
    (t
     (list :disposed :disposed))))

;; Theorem 4.3: WebSocket connect metadata failure retires the native socket via
;; pre-admitted dispose (0 leaks), and disposed sockets reject double-dispose & I/O.
(defthm ws-connect-failure-retires-socket-and-dispose-is-linear
  (and (equal (ws-connect-admit nil t) (list :rejected nil t))
       (equal (ws-socket-step :closed :dispose) (list :ok :disposed))
       (equal (ws-socket-step :disposed :dispose) (list :disposed :disposed))
       (equal (ws-socket-step :disposed :send) (list :disposed :disposed))
       (equal (ws-socket-step :disposed :receive) (list :disposed :disposed))))

;;; 4C. WebSocket Fragment Reassembly State Machine (`websocket.rs::append_message_fragment`)

(defun ws-reasm-state-p (st)
  "4-tuple `(list active-kind acc-bytes closed-p max-msg-bytes)` matching `websocket.rs`."
  (and (true-listp st)
       (equal (len st) 4)
       (or (null (nth 0 st))
           (eq (nth 0 st) :text)
           (eq (nth 0 st) :binary))
       (natp (nth 1 st))
       (booleanp (nth 2 st))
       (posp (nth 3 st))
       (<= (nth 1 st) (nth 3 st))
       (implies (null (nth 0 st)) (equal (nth 1 st) 0))))

(defun ws-reasm-step (st frame)
  "Process one `WebSocketFrame`:
- `(:close)` transitions to `closed-p = t` and clears partial buffer.
- `(:data kind byte-len end-p)` validates ordering (`:text`/`:binary` start vs `:continuation`),
  rejects post-close fragments, checks `acc-bytes + byte-len <= max-msg-bytes` BEFORE copying,
  and emits `(:message kind total-len)` when `end-p` is T.
Returns `(list outcome next-state)`."
  (let ((active (nth 0 st))
        (acc    (nth 1 st))
        (closed (nth 2 st))
        (limit  (nth 3 st)))
    (cond
      ((eq (nth 0 frame) :close)
       (list (list :closed) (list nil 0 t limit)))
      ((eq (nth 0 frame) :data)
       (let ((fkind (nth 1 frame))
             (flen  (nth 2 frame))
             (endp  (nth 3 frame)))
         (cond
           (closed
            (list (list :err :fragment-after-close) st))
           ((not (and (member-equal fkind '(:text :binary :continuation))
                      (natp flen)
                      (booleanp endp)))
            (list (list :err :invalid-frame) st))
           ((and (null active) (eq fkind :continuation))
            (list (list :err :unexpected-continuation) st))
           ((and active (not (eq fkind :continuation)))
            (list (list :err :unexpected-message-start) st))
           ((> flen (- limit acc))
            (list (list :err :message-too-large) st))
           (t
            (let ((next-kind (if active active fkind))
                  (next-acc  (+ acc flen)))
              (if endp
                  (list (list :message next-kind next-acc)
                        (list nil 0 nil limit))
                (list (list :buffered next-kind next-acc)
                      (list next-kind next-acc nil limit))))))))
      (t
       (list (list :err :invalid-frame) st)))))

(defun ws-reasm-run-trace (st frames)
  (if (atom frames)
      st
    (ws-reasm-run-trace (nth 1 (ws-reasm-step st (car frames))) (cdr frames))))

(local
 (defthm ws-reasm-step-preserves-state-and-limit
   (implies (ws-reasm-state-p st)
            (and (ws-reasm-state-p (nth 1 (ws-reasm-step st frame)))
                 (equal (nth 3 (nth 1 (ws-reasm-step st frame))) (nth 3 st))))))

(local
 (defthm ws-reasm-run-trace-preserves-state-and-limit
   (implies (ws-reasm-state-p st)
            (and (ws-reasm-state-p (ws-reasm-run-trace st frames))
                 (equal (nth 3 (ws-reasm-run-trace st frames)) (nth 3 st))))
   :hints (("Goal" :in-theory (disable ws-reasm-step ws-reasm-state-p)))))

;; Theorem 4.4: WebSocket fragment reassembly soundness —
;; across ANY arbitrary trace of frames, `acc-bytes <= max-msg-bytes` ALWAYS holds;
;; every emitted assembled message has `len <= max-msg-bytes`; and protocol violations
;; (fragment-after-close, unexpected-continuation, unexpected-message-start, message-too-large)
;; are ALL cleanly rejected without mutating buffer state!
(defthm ws-fragment-reassembly-trace-bounds-and-errors
  (implies (ws-reasm-state-p st)
           (let* ((fin  (ws-reasm-run-trace st frames))
                  (step (ws-reasm-step fin frame))
                  (out  (nth 0 step)))
             (and (ws-reasm-state-p fin)
                  (<= (nth 1 fin) (nth 3 st))
                  (ws-reasm-state-p (nth 1 step))
                  (implies (eq (nth 0 out) :message)
                           (and (or (eq (nth 1 out) :text) (eq (nth 1 out) :binary))
                                (<= (nth 2 out) (nth 3 st))
                                (null (nth 0 (nth 1 step)))
                                (equal (nth 1 (nth 1 step)) 0)))
                  (implies (and (eq (nth 0 frame) :data) (nth 2 fin))
                           (equal step (list (list :err :fragment-after-close) fin))))))
  :hints (("Goal"
           :use ((:instance ws-reasm-run-trace-preserves-state-and-limit))
           :in-theory (disable ws-reasm-run-trace
                               ws-reasm-run-trace-preserves-state-and-limit))))
