;;;; cl/formal/kernels/cache-accounting-kernel.lisp
;;;;
;;;; Domain 17: Guard-verified pure ANSI-CL bounded LRU + byte-budget + TTL
;;;; cache accounting kernel:
;;;; - `cache-config-valid-p` (rejects `max-entries == 0` or `max-total-bytes == 0`)
;;;; - `cache-entry-sum-bytes` (exact entry byte sum)
;;;; - `cache-put-step` (single-entry oversize rejection, TTL expiry purge,
;;;;   overwrite-delta accounting, and LRU eviction until `len <= max-entries`
;;;;   and `total-bytes <= max-total-bytes`)
;;;; - `cache-get-step` (TTL expiry check + LRU touch to MRU tail)
;;;; - `cache-invalidate-step`, `cache-clear-step`, `cache-reconfigure-step`
;;;;
;;;; Entries are stored in exact LRU order: oldest (LRU) at head, newest (MRU) at tail.
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `cl/formal/mandrill-formal-kernels.asd` with
;;;; ZERO ACL2 runtime packages loaded.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; 1. Configuration & Entry Data Model ---------------------------------------

(defun cache-config-valid-p (max-entries max-total-bytes)
  "Validate cache capacity bounds: both `max-entries` and `max-total-bytes` must be >= 1."
  (declare (xargs :guard t :verify-guards t))
  (if (and (posp max-entries)
           (posp max-total-bytes))
      t
    nil))

(defun cache-entry-p (e)
  "3-tuple `(list key entry-bytes expires-at)` where `entry-bytes` is a nat and
`expires-at` is either `nil` (no expiry) or a nat monotonic timestamp."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp e)
       (equal (len e) 3)
       (natp (nth 1 e))
       (or (null (nth 2 e))
           (natp (nth 2 e)))))

(defun make-cache-entry (key entry-bytes expires-at)
  (declare (xargs :guard (and (natp entry-bytes)
                              (or (null expires-at) (natp expires-at)))
                  :verify-guards t))
  (list key entry-bytes expires-at))

(defun cache-entry-key (e)
  (declare (xargs :guard (cache-entry-p e) :verify-guards t))
  (nth 0 e))

(defun cache-entry-bytes (e)
  (declare (xargs :guard (cache-entry-p e) :verify-guards t))
  (nth 1 e))

(defun cache-entry-expires-at (e)
  (declare (xargs :guard (cache-entry-p e) :verify-guards t))
  (nth 2 e))

(defun cache-entry-expired-p (e now)
  "T iff `e` has a finite `expires-at` and `now >= expires-at`."
  (declare (xargs :guard (and (cache-entry-p e) (natp now)) :verify-guards t))
  (let ((exp (cache-entry-expires-at e)))
    (if (and (natp exp) (>= now exp))
        t
      nil)))

(defun cache-entries-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (cache-entry-p (car xs))
         (cache-entries-p (cdr xs)))))

(defun cache-has-key-p (key xs)
  (declare (xargs :guard (cache-entries-p xs) :verify-guards t))
  (cond
    ((atom xs) nil)
    ((equal (cache-entry-key (car xs)) key) t)
    (t (cache-has-key-p key (cdr xs)))))

(defun cache-no-dup-keys-p (xs)
  (declare (xargs :guard (cache-entries-p xs) :verify-guards t))
  (if (atom xs)
      t
    (and (not (cache-has-key-p (cache-entry-key (car xs)) (cdr xs)))
         (cache-no-dup-keys-p (cdr xs)))))

(defun cache-entry-sum-bytes (xs)
  "Exact sum of `entry-bytes` across all entries in `xs`."
  (declare (xargs :guard (cache-entries-p xs) :verify-guards t))
  (if (atom xs)
      0
    (+ (cache-entry-bytes (car xs))
       (cache-entry-sum-bytes (cdr xs)))))

(local
 (defthm ca-natp-sum-bytes
   (implies (cache-entries-p xs)
            (natp (cache-entry-sum-bytes xs)))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm ca-true-listp-of-entries
   (implies (cache-entries-p xs)
            (true-listp xs))))

(defun cache-lookup-entry (key xs)
  (declare (xargs :guard (cache-entries-p xs) :verify-guards t))
  (cond
    ((atom xs) nil)
    ((equal (cache-entry-key (car xs)) key) (car xs))
    (t (cache-lookup-entry key (cdr xs)))))

(local
 (defthm ca-entry-p-of-lookup
   (implies (and (cache-entries-p xs)
                 (cache-lookup-entry key xs))
            (cache-entry-p (cache-lookup-entry key xs)))))

(local
 (defthm ca-lookup-iff-has-key
   (implies (cache-entries-p xs)
            (iff (cache-lookup-entry key xs)
                 (cache-has-key-p key xs)))))

;;; 2. Cache State Representation ---------------------------------------------

(defun cache-state-p (st)
  "Well-formed cache state 4-tuple `(list max-entries max-total-bytes entries total-bytes)`
enforcing valid positive bounds, unique keys, exact byte sum conservation,
`len(entries) <= max-entries`, and `total-bytes <= max-total-bytes`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp st)
       (equal (len st) 4)
       (cache-config-valid-p (nth 0 st) (nth 1 st))
       (cache-entries-p (nth 2 st))
       (cache-no-dup-keys-p (nth 2 st))
       (natp (nth 3 st))
       (equal (nth 3 st) (cache-entry-sum-bytes (nth 2 st)))
       (<= (len (nth 2 st)) (nth 0 st))
       (<= (nth 3 st) (nth 1 st))))

(defun make-cache-state (max-entries max-total-bytes)
  "Construct an empty cache state after validating positive bounds.
Returns `(:ok state)` or `(:err :invalid-config)`."
  (declare (xargs :guard t :verify-guards t))
  (if (not (cache-config-valid-p max-entries max-total-bytes))
      (list :err :invalid-config)
    (list :ok (list max-entries max-total-bytes nil 0))))

(defun cache-state-max-entries (st)
  (declare (xargs :guard (cache-state-p st) :verify-guards t))
  (nth 0 st))

(defun cache-state-max-total-bytes (st)
  (declare (xargs :guard (cache-state-p st) :verify-guards t))
  (nth 1 st))

(defun cache-state-entries (st)
  (declare (xargs :guard (cache-state-p st) :verify-guards t))
  (nth 2 st))

(defun cache-state-total-bytes (st)
  (declare (xargs :guard (cache-state-p st) :verify-guards t))
  (nth 3 st))

(defun cache-state-count (st)
  (declare (xargs :guard (cache-state-p st) :verify-guards t))
  (len (nth 2 st)))

;;; 3. Internal Pure List Helpers (TTL Purge, Key Removal, LRU Eviction) ------

(defun cache-purge-expired (xs now)
  "Remove all entries expired at `now`, preserving LRU order of surviving entries."
  (declare (xargs :guard (and (cache-entries-p xs) (natp now)) :verify-guards t))
  (cond
    ((atom xs) nil)
    ((cache-entry-expired-p (car xs) now)
     (cache-purge-expired (cdr xs) now))
    (t
     (cons (car xs) (cache-purge-expired (cdr xs) now)))))

(local
 (defthm ca-entries-p-of-purge
   (implies (and (cache-entries-p xs) (natp now))
            (cache-entries-p (cache-purge-expired xs now)))))

(local
 (defthm ca-has-key-of-purge
   (implies (and (cache-entries-p xs) (natp now)
                 (cache-has-key-p k (cache-purge-expired xs now)))
            (cache-has-key-p k xs))))

(local
 (defthm ca-no-dup-of-purge
   (implies (and (cache-entries-p xs) (cache-no-dup-keys-p xs) (natp now))
            (cache-no-dup-keys-p (cache-purge-expired xs now)))))

(defun cache-remove-key (key xs)
  "Remove all entries matching `key` from `xs`, preserving relative LRU order."
  (declare (xargs :guard (cache-entries-p xs) :verify-guards t))
  (cond
    ((atom xs) nil)
    ((equal (cache-entry-key (car xs)) key)
     (cache-remove-key key (cdr xs)))
    (t
     (cons (car xs) (cache-remove-key key (cdr xs))))))

(defun cache-removed-bytes (key xs)
  "Exact sum of bytes removed by `(cache-remove-key key xs)`."
  (declare (xargs :guard (cache-entries-p xs) :verify-guards t))
  (cond
    ((atom xs) 0)
    ((equal (cache-entry-key (car xs)) key)
     (+ (cache-entry-bytes (car xs))
        (cache-removed-bytes key (cdr xs))))
    (t
     (cache-removed-bytes key (cdr xs)))))

(local
 (defthm ca-entries-p-of-remove
   (implies (cache-entries-p xs)
            (cache-entries-p (cache-remove-key key xs)))))

(local
 (defthm ca-natp-removed-bytes
   (implies (cache-entries-p xs)
            (natp (cache-removed-bytes key xs)))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm ca-sum-remove-conservation
   (implies (cache-entries-p xs)
            (equal (+ (cache-entry-sum-bytes (cache-remove-key key xs))
                      (cache-removed-bytes key xs))
                   (cache-entry-sum-bytes xs)))))

(local
 (defthm ca-has-key-of-remove
   (implies (cache-entries-p xs)
            (iff (cache-has-key-p k (cache-remove-key key xs))
                 (and (not (equal k key))
                      (cache-has-key-p k xs))))))

(local
 (defthm ca-no-dup-of-remove
   (implies (and (cache-entries-p xs) (cache-no-dup-keys-p xs))
            (cache-no-dup-keys-p (cache-remove-key key xs)))))

(defun cache-evict-lru-aux (xs total-bytes cap-entries cap-bytes evicted)
  "Evict oldest (head-of-list) LRU entries until `(len xs) <= cap-entries` AND
`total-bytes <= cap-bytes`. Returns `(list remaining-entries remaining-bytes evicted-count)`."
  (declare (xargs :guard (and (cache-entries-p xs)
                              (natp total-bytes)
                              (equal total-bytes (cache-entry-sum-bytes xs))
                              (natp cap-entries)
                              (natp cap-bytes)
                              (natp evicted))
                  :measure (len xs)
                  :verify-guards t))
  (if (or (atom xs)
          (and (<= (len xs) cap-entries)
               (<= total-bytes cap-bytes)))
      (list xs total-bytes evicted)
    (cache-evict-lru-aux (cdr xs)
                         (- total-bytes (cache-entry-bytes (car xs)))
                         cap-entries
                         cap-bytes
                         (+ evicted 1))))

(local
 (defthm ca-evict-aux-preserves-entries-p
   (implies (and (cache-entries-p xs)
                 (natp total-bytes)
                 (equal total-bytes (cache-entry-sum-bytes xs))
                 (natp cap-entries)
                 (natp cap-bytes)
                 (natp evicted))
            (and (true-listp (car (cache-evict-lru-aux xs total-bytes cap-entries cap-bytes evicted)))
                 (cache-entries-p (car (cache-evict-lru-aux xs total-bytes cap-entries cap-bytes evicted)))
                 (natp (nth 1 (cache-evict-lru-aux xs total-bytes cap-entries cap-bytes evicted)))
                 (acl2-numberp (nth 1 (cache-evict-lru-aux xs total-bytes cap-entries cap-bytes evicted)))
                 (equal (nth 1 (cache-evict-lru-aux xs total-bytes cap-entries cap-bytes evicted))
                        (cache-entry-sum-bytes (car (cache-evict-lru-aux xs total-bytes cap-entries cap-bytes evicted))))
                 (<= (len (car (cache-evict-lru-aux xs total-bytes cap-entries cap-bytes evicted)))
                     cap-entries)
                 (<= (nth 1 (cache-evict-lru-aux xs total-bytes cap-entries cap-bytes evicted))
                     cap-bytes)
                 (natp (nth 2 (cache-evict-lru-aux xs total-bytes cap-entries cap-bytes evicted)))))))

(local (in-theory (disable cache-evict-lru-aux)))

;;; 4. Exported Pure Cache State Transitions ----------------------------------

(defun cache-put-step (st key entry-bytes now ttl-ms)
  "Pure state transition for `cache_put`:
1. Rejects invalid arguments with `(:err :invalid-arg st)`.
2. Rejects any single entry with `entry-bytes > max-total-bytes` using
   `(:err :memory-underbudget st)` WITHOUT mutating or evicting any entry.
3. Purges entries expired at `now`.
4. Applies exact overwrite-delta subtraction if `key` is already live.
5. Evicts oldest LRU entries until `(len live) <= max-entries - 1` and
   `total-bytes <= max-total-bytes - entry-bytes`.
6. Appends the new entry at the MRU tail and returns `(:ok next-state evicted-count)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (and (cache-state-p st)
               (natp entry-bytes)
               (natp now)
               (or (null ttl-ms) (natp ttl-ms))))
     (list :err :invalid-arg st))
    ((> entry-bytes (cache-state-max-total-bytes st))
     (list :err :memory-underbudget st))
    (t
     (let* ((max-e    (cache-state-max-entries st))
            (max-b    (cache-state-max-total-bytes st))
            (live1    (cache-purge-expired (cache-state-entries st) now))
            (live2    (cache-remove-key key live1))
            (bytes2   (cache-entry-sum-bytes live2))
            (ev-res   (cache-evict-lru-aux live2
                                           bytes2
                                           (- max-e 1)
                                           (- max-b entry-bytes)
                                           0))
            (kept     (nth 0 ev-res))
            (kept-b   (nth 1 ev-res))
            (ev-cnt   (nth 2 ev-res))
            (exp-at   (if (posp ttl-ms) (+ now ttl-ms) nil))
            (new-ent  (make-cache-entry key entry-bytes exp-at))
            (entries3 (append kept (list new-ent)))
            (bytes3   (+ kept-b entry-bytes)))
       (list :ok (list max-e max-b entries3 bytes3) ev-cnt)))))

(defun cache-get-step (st key now)
  "Pure state transition for `cache_get`:
- Returns `(:err :invalid-arg st)` on malformed inputs.
- Returns `(:miss st)` if `key` is absent.
- Returns `(:expired next-state)` if `key` is present but expired at `now`
  (removing the expired entry and subtracting its exact bytes).
- Returns `(:hit entry next-state)` if `key` is live, moving `entry` to the MRU tail."
  (declare (xargs :guard t :verify-guards t))
  (if (not (and (cache-state-p st) (natp now)))
      (list :err :invalid-arg st)
    (let* ((entries (cache-state-entries st))
           (ent     (cache-lookup-entry key entries)))
      (cond
        ((null ent)
         (list :miss st))
        ((cache-entry-expired-p ent now)
         (let* ((rest-e (cache-remove-key key entries))
                (rem-b  (cache-removed-bytes key entries))
                (next-b (- (cache-state-total-bytes st) rem-b)))
           (list :expired
                 (list (cache-state-max-entries st)
                       (cache-state-max-total-bytes st)
                       rest-e
                       next-b))))
        (t
         (let* ((rest-e   (cache-remove-key key entries))
                (touched  (append rest-e (list ent))))
           (list :hit
                 ent
                 (list (cache-state-max-entries st)
                       (cache-state-max-total-bytes st)
                       touched
                       (cache-state-total-bytes st)))))))))

(defun cache-invalidate-step (st key)
  "Pure state transition for `cache_invalidate`:
Returns `(:ok next-state)` if `key` was present and removed (subtracting its exact bytes),
`(:not-found st)` if `key` was absent, or `(:err :invalid-arg st)`."
  (declare (xargs :guard t :verify-guards t))
  (if (not (cache-state-p st))
      (list :err :invalid-arg st)
    (let ((entries (cache-state-entries st)))
      (if (not (cache-has-key-p key entries))
          (list :not-found st)
        (let* ((rest-e (cache-remove-key key entries))
               (rem-b  (cache-removed-bytes key entries))
               (next-b (- (cache-state-total-bytes st) rem-b)))
          (list :ok
                (list (cache-state-max-entries st)
                      (cache-state-max-total-bytes st)
                      rest-e
                      next-b)))))))

(defun cache-clear-step (st)
  "Pure state transition for `cache_clear`: resets entries to NIL and total-bytes to 0."
  (declare (xargs :guard t :verify-guards t))
  (if (not (cache-state-p st))
      (list :err :invalid-arg st)
    (list :ok (list (cache-state-max-entries st)
                    (cache-state-max-total-bytes st)
                    nil
                    0))))

(defun cache-reconfigure-step (st new-max-entries new-max-total-bytes now)
  "Reconfigure cache bounds while purging expired entries at `now` and evicting
oldest LRU entries down to `(new-max-entries, new-max-total-bytes)`.
Rejects invalid bounds without mutating `st`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (and (cache-state-p st) (natp now)))
     (list :err :invalid-arg st))
    ((not (cache-config-valid-p new-max-entries new-max-total-bytes))
     (list :err :invalid-config st))
    (t
     (let* ((live   (cache-purge-expired (cache-state-entries st) now))
            (live-b (cache-entry-sum-bytes live))
            (ev-res (cache-evict-lru-aux live live-b new-max-entries new-max-total-bytes 0))
            (kept   (nth 0 ev-res))
            (kept-b (nth 1 ev-res))
            (ev-cnt (nth 2 ev-res)))
       (list :ok (list new-max-entries new-max-total-bytes kept kept-b) ev-cnt)))))
