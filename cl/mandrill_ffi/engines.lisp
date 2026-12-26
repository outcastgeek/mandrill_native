;;;; CFFI bindings for Phase R16a + R16b opt-in zero-cost `crates/effect` engines:
;;;;   Group A (32 exports, `c_api_engines_a.rs`):
;;;;     - Status (`mandrill_engines_a_stats`)
;;;;     - STM (`mandrill_stm_*`)
;;;;     - Persistence KV / Queue / RateLimiter (`mandrill_persist_kv_*`,
;;;;       `mandrill_persist_queue_*`, `mandrill_ratelimit_*`)
;;;;     - Workflow (`mandrill_workflow_*`)
;;;;     - Cluster (`mandrill_cluster_*`)
;;;;   Group B (22 exports, `c_api_engines_b.rs`):
;;;;     - Status (`mandrill_engines_b_stats`)
;;;;     - EventLog & Projections (`mandrill_eventlog_*`)
;;;;     - Typed RPC (`mandrill_rpc_*`)
;;;;     - Reactivity & Hydration (`mandrill_reactivity_*`)
;;;;     - Schedule / RequestResolver / Service / Job
;;;;       (`mandrill_schedule_eval`, `mandrill_resolver_batch_dedup`,
;;;;        `mandrill_service_job_exec`)
;;;;
;;;; Total: 54 zero-JSON C-ABI exports.

(in-package #:mandrill-ffi)

;; ===========================================================================
;; Pure-Lisp Value Structs Mirroring Engine C-ABI Descriptors
;; ===========================================================================

(defstruct engines-a-stats
  (active-handles 0 :type (unsigned-byte 64))
  (total-reserved-bytes 0 :type (unsigned-byte 64))
  (stm-handles 0 :type (unsigned-byte 32))
  (persist-kv-handles 0 :type (unsigned-byte 32))
  (persist-queue-handles 0 :type (unsigned-byte 32))
  (ratelimit-handles 0 :type (unsigned-byte 32))
  (workflow-handles 0 :type (unsigned-byte 32))
  (cluster-handles 0 :type (unsigned-byte 32)))

(defstruct stm-config
  (max-cells 64 :type (unsigned-byte 32))
  (max-reads 32 :type (unsigned-byte 32))
  (max-writes 32 :type (unsigned-byte 32))
  (max-journals 8 :type (unsigned-byte 32))
  (max-retry-waiters 4 :type (unsigned-byte 32))
  (value-slots 256 :type (unsigned-byte 32))
  (queue-items 64 :type (unsigned-byte 32))
  (queue-snapshots 8 :type (unsigned-byte 32))
  (queue-items-per-snapshot 64 :type (unsigned-byte 32))
  (max-conflicts 8 :type (unsigned-byte 32)))

(defstruct persist-kv-config
  (entries 128 :type (unsigned-byte 32))
  (key-slots 160 :type (unsigned-byte 32))
  (key-bytes 256 :type (unsigned-byte 32))
  (value-slots 192 :type (unsigned-byte 32))
  (value-bytes 4096 :type (unsigned-byte 32))
  (batches 4 :type (unsigned-byte 32))
  (keys-per-batch 16 :type (unsigned-byte 32)))

(defstruct engines-b-stats
  (active-handles 0 :type (unsigned-byte 64))
  (total-reserved-bytes 0 :type (unsigned-byte 64))
  (eventlog-handles 0 :type (unsigned-byte 64))
  (rpc-handles 0 :type (unsigned-byte 64))
  (reactivity-handles 0 :type (unsigned-byte 64)))

(defstruct rpc-envelope-meta
  (kind 0 :type (unsigned-byte 32))
  (version 0 :type (unsigned-byte 32))
  (sequence 0 :type (unsigned-byte 64))
  (call-id "" :type string)
  (op-name "" :type string)
  (payload-len 0 :type (unsigned-byte 32)))

;; ===========================================================================
;; Group A Raw C-ABI Entrypoints (32 exports, `c_api_engines_a.rs`)
;; ===========================================================================

;; 1. Status & Zero-Cost Audit (1)
(def-rt-cfun "mandrill_engines_a_stats" %engines-a-stats
  ((runtime :pointer) (out-stats :pointer)))

;; 2. STM (`effect::transactional`) (7)
(def-rt-cfun "mandrill_stm_create" %stm-create
  ((runtime :pointer) (cfg-ptr :pointer) (out-handle :pointer)))

(def-rt-cfun "mandrill_stm_destroy" %stm-destroy
  ((runtime :pointer) (handle :uint64)))

(def-rt-cfun "mandrill_stm_ref_create" %stm-ref-create
  ((runtime :pointer) (handle :uint64)
   (initial-val-ptr :pointer) (initial-val-len mandrill-usize)
   (out-ref-id :pointer)))

(def-rt-cfun "mandrill_stm_ref_get" %stm-ref-get
  ((runtime :pointer) (handle :uint64) (ref-id :uint64)
   (out-ver :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_stm_tx_commit" %stm-tx-commit
  ((runtime :pointer) (handle :uint64)
   (reads-ptr :pointer) (reads-len mandrill-usize)
   (writes-ptr :pointer) (writes-len mandrill-usize)
   (out-committed :pointer)))

(def-rt-cfun "mandrill_stm_queue_offer" %stm-queue-offer
  ((runtime :pointer) (handle :uint64)
   (item-ptr :pointer) (item-len mandrill-usize)))

(def-rt-cfun "mandrill_stm_queue_take" %stm-queue-take
  ((runtime :pointer) (handle :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; 3. Persistence: `PreparedMemoryKeyValueStore` (7)
(def-rt-cfun "mandrill_persist_kv_create" %persist-kv-create
  ((runtime :pointer) (cfg-ptr :pointer) (out-handle :pointer)))

(def-rt-cfun "mandrill_persist_kv_destroy" %persist-kv-destroy
  ((runtime :pointer) (handle :uint64)))

(def-rt-cfun "mandrill_persist_kv_put" %persist-kv-put
  ((runtime :pointer) (handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (val-ptr :pointer) (val-len mandrill-usize)
   (ttl-ms :uint64) (out-rev :pointer)))

(def-rt-cfun "mandrill_persist_kv_get" %persist-kv-get
  ((runtime :pointer) (handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (out-rev :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_persist_kv_cas" %persist-kv-cas
  ((runtime :pointer) (handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (expected-rev :uint64)
   (new-val-ptr :pointer) (new-val-len mandrill-usize)
   (ttl-ms :uint64)
   (out-new-rev :pointer) (out-swapped :pointer)))

(def-rt-cfun "mandrill_persist_kv_remove" %persist-kv-remove
  ((runtime :pointer) (handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)))

(def-rt-cfun "mandrill_persist_kv_cleanup_expired" %persist-kv-cleanup-expired
  ((runtime :pointer) (handle :uint64) (out-removed :pointer)))

;; 4. Persistence: `PersistedQueue` (5)
(def-rt-cfun "mandrill_persist_queue_create" %persist-queue-create
  ((runtime :pointer) (capacity mandrill-usize) (out-handle :pointer)))

(def-rt-cfun "mandrill_persist_queue_destroy" %persist-queue-destroy
  ((runtime :pointer) (handle :uint64)))

(def-rt-cfun "mandrill_persist_queue_offer" %persist-queue-offer
  ((runtime :pointer) (handle :uint64)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-id :pointer)))

(def-rt-cfun "mandrill_persist_queue_claim" %persist-queue-claim
  ((runtime :pointer) (handle :uint64)
   (out-claim-id :pointer) (out-gen :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_persist_queue_settle" %persist-queue-settle
  ((runtime :pointer) (handle :uint64)
   (claim-id :uint64) (claim-gen :uint64) (action :uint32)))

;; 5. Persistence: `RateLimiter` (4)
(def-rt-cfun "mandrill_ratelimit_create" %ratelimit-create
  ((runtime :pointer) (limit :uint64) (window-ms :uint64)
   (min-limit :uint64) (max-limit :uint64) (out-handle :pointer)))

(def-rt-cfun "mandrill_ratelimit_destroy" %ratelimit-destroy
  ((runtime :pointer) (handle :uint64)))

(def-rt-cfun "mandrill_ratelimit_check" %ratelimit-check
  ((runtime :pointer) (handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (out-allowed :pointer) (out-remaining :pointer)))

(def-rt-cfun "mandrill_ratelimit_feedback" %ratelimit-feedback
  ((runtime :pointer) (handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (signal :uint32) (out-new-limit :pointer)))

;; 6. Workflow (`PreparedMemoryWorkflowEngine`) (3)
(def-rt-cfun "mandrill_workflow_engine_create" %workflow-engine-create
  ((runtime :pointer) (max-steps :uint32) (max-history :uint32) (out-handle :pointer)))

(def-rt-cfun "mandrill_workflow_engine_destroy" %workflow-engine-destroy
  ((runtime :pointer) (handle :uint64)))

(def-rt-cfun "mandrill_workflow_run" %workflow-run
  ((runtime :pointer) (handle :uint64)
   (run-id-ptr :pointer) (run-id-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (fail-step :uint32)
   (out-status :pointer) (out-exec-count :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; 7. Cluster (`MemoryClusterMessageStore` + `PreparedClusterRunnerMemory`) (5)
(def-rt-cfun "mandrill_cluster_create" %cluster-create
  ((runtime :pointer) (shard-count :uint32) (out-handle :pointer)))

(def-rt-cfun "mandrill_cluster_destroy" %cluster-destroy
  ((runtime :pointer) (handle :uint64)))

(def-rt-cfun "mandrill_cluster_lease_acquire" %cluster-lease-acquire
  ((runtime :pointer) (handle :uint64)
   (entity-type-ptr :pointer) (entity-type-len mandrill-usize)
   (entity-id-ptr :pointer) (entity-id-len mandrill-usize)
   (owner-ptr :pointer) (owner-len mandrill-usize)
   (ttl-ms :uint64) (out-gen :pointer)))

(def-rt-cfun "mandrill_cluster_lease_check" %cluster-lease-check
  ((runtime :pointer) (handle :uint64)
   (entity-type-ptr :pointer) (entity-type-len mandrill-usize)
   (entity-id-ptr :pointer) (entity-id-len mandrill-usize)
   (generation :uint64) (now-ms :int64) (out-valid :pointer)))

(def-rt-cfun "mandrill_cluster_dispatch" %cluster-dispatch
  ((runtime :pointer) (handle :uint64)
   (entity-type-ptr :pointer) (entity-type-len mandrill-usize)
   (entity-id-ptr :pointer) (entity-id-len mandrill-usize)
   (generation :uint64)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; ===========================================================================
;; Group B Raw C-ABI Entrypoints (22 exports, `c_api_engines_b.rs`)
;; ===========================================================================

;; 1. Status & Zero-Cost Audit (1)
(def-rt-cfun "mandrill_engines_b_stats" %engines-b-stats
  ((runtime :pointer) (out-stats :pointer)))

;; 2. EventLog & Projections (6)
(def-rt-cfun "mandrill_eventlog_create" %eventlog-create
  ((runtime :pointer) (max-events mandrill-usize) (out-handle :pointer)))

(def-rt-cfun "mandrill_eventlog_destroy" %eventlog-destroy
  ((runtime :pointer) (handle :uint64)))

(def-rt-cfun "mandrill_eventlog_append" %eventlog-append
  ((runtime :pointer) (handle :uint64)
   (event-id-ptr :pointer) (event-id-len mandrill-usize)
   (event-type-ptr :pointer) (event-type-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-seq :pointer) (out-deduplicated :pointer)))

(def-rt-cfun "mandrill_eventlog_read_from" %eventlog-read-from
  ((runtime :pointer) (handle :uint64) (from-seq :uint64) (max-items mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_eventlog_projection_advance" %eventlog-projection-advance
  ((runtime :pointer) (handle :uint64)
   (proj-name-ptr :pointer) (proj-name-len mandrill-usize)
   (target-seq :uint64) (out-checkpoint :pointer)))

(def-rt-cfun "mandrill_eventlog_compact" %eventlog-compact
  ((runtime :pointer) (handle :uint64)
   (compact-up-to :uint64) (min-retained-seq :uint64) (has-permit :uint32)
   (out-compacted :pointer)))

;; 3. Typed RPC (6)
(def-rt-cfun "mandrill_rpc_create" %rpc-create
  ((runtime :pointer) (max-payload-bytes mandrill-usize) (max-inflight mandrill-usize)
   (out-handle :pointer)))

(def-rt-cfun "mandrill_rpc_destroy" %rpc-destroy
  ((runtime :pointer) (handle :uint64)))

(def-rt-cfun "mandrill_rpc_encode_envelope" %rpc-encode-envelope
  ((runtime :pointer) (handle :uint64) (kind :uint32) (version :uint32)
   (call-id-ptr :pointer) (call-id-len mandrill-usize)
   (op-name-ptr :pointer) (op-name-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_rpc_decode_envelope" %rpc-decode-envelope
  ((runtime :pointer) (handle :uint64)
   (wire-ptr :pointer) (wire-len mandrill-usize)
   (out-meta :pointer)
   (out-payload-ptr :pointer) (out-payload-cap mandrill-usize) (out-payload-len :pointer)))

(def-rt-cfun "mandrill_rpc_call_inprocess" %rpc-call-inprocess
  ((runtime :pointer) (handle :uint64)
   (op-name-ptr :pointer) (op-name-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_rpc_stream_cancel" %rpc-stream-cancel
  ((runtime :pointer) (handle :uint64)
   (call-id-ptr :pointer) (call-id-len mandrill-usize)
   (out-cancelled :pointer)))

;; 4. Reactivity & Hydration (6)
(def-rt-cfun "mandrill_reactivity_create" %reactivity-create
  ((runtime :pointer) (max-keys mandrill-usize) (max-depth mandrill-usize)
   (out-handle :pointer)))

(def-rt-cfun "mandrill_reactivity_destroy" %reactivity-destroy
  ((runtime :pointer) (handle :uint64)))

(def-rt-cfun "mandrill_reactivity_atom_set" %reactivity-atom-set
  ((runtime :pointer) (handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (val-ptr :pointer) (val-len mandrill-usize)
   (out-rev :pointer)))

(def-rt-cfun "mandrill_reactivity_atom_get" %reactivity-atom-get
  ((runtime :pointer) (handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (out-rev :pointer)
   (out-val-ptr :pointer) (out-val-cap mandrill-usize) (out-val-len :pointer)))

(def-rt-cfun "mandrill_reactivity_invalidate" %reactivity-invalidate
  ((runtime :pointer) (handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (out-new-rev :pointer)))

(def-rt-cfun "mandrill_reactivity_hydrate" %reactivity-hydrate
  ((runtime :pointer) (handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (hydrated-ptr :pointer) (hydrated-len mandrill-usize)
   (policy :uint32)
   (out-final-ptr :pointer) (out-final-cap mandrill-usize) (out-final-len :pointer)))

;; 5. Schedule / RequestResolver / Service / Job (3)
(def-rt-cfun "mandrill_schedule_eval" %schedule-eval
  ((runtime :pointer) (attempt :uint32) (max-attempts :uint32) (base-delay-ms :uint64)
   (out-allowed :pointer) (out-delay-ms :pointer)))

(def-rt-cfun "mandrill_resolver_batch_dedup" %resolver-batch-dedup
  ((runtime :pointer)
   (keys-packed-ptr :pointer) (keys-packed-len mandrill-usize)
   (out-unique-count :pointer)
   (out-dedup-ptr :pointer) (out-dedup-cap mandrill-usize) (out-dedup-len :pointer)))

(def-rt-cfun "mandrill_service_job_exec" %service-job-exec
  ((runtime :pointer) (mode :uint32)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; ===========================================================================
;; High-Level Marshalling Helpers
;; ===========================================================================

(defun %read-fixed-utf8-field (ptr byte-len)
  (if (zerop byte-len)
      ""
      (cffi:foreign-string-to-lisp ptr :count byte-len :encoding :utf-8)))

(defun %unpack-engines-a-stats (ptr)
  (cffi:with-foreign-slots ((active-handles total-reserved-bytes
                             stm-handles persist-kv-handles persist-queue-handles
                             ratelimit-handles workflow-handles cluster-handles)
                            ptr (:struct mandrill-engines-a-stats))
    (make-engines-a-stats
     :active-handles active-handles
     :total-reserved-bytes total-reserved-bytes
     :stm-handles stm-handles
     :persist-kv-handles persist-kv-handles
     :persist-queue-handles persist-queue-handles
     :ratelimit-handles ratelimit-handles
     :workflow-handles workflow-handles
     :cluster-handles cluster-handles)))

(defun %unpack-engines-b-stats (ptr)
  (cffi:with-foreign-slots ((active-handles total-reserved-bytes
                             eventlog-handles rpc-handles reactivity-handles)
                            ptr (:struct mandrill-engines-b-stats))
    (make-engines-b-stats
     :active-handles active-handles
     :total-reserved-bytes total-reserved-bytes
     :eventlog-handles eventlog-handles
     :rpc-handles rpc-handles
     :reactivity-handles reactivity-handles)))

(defun %unpack-rpc-envelope-meta (ptr)
  (cffi:with-foreign-slots ((kind version sequence call-id-len op-name-len payload-len)
                            ptr (:struct mandrill-rpc-envelope-meta))
    (let ((cid-ptr (cffi:foreign-slot-pointer ptr '(:struct mandrill-rpc-envelope-meta) 'call-id-buf))
          (op-ptr  (cffi:foreign-slot-pointer ptr '(:struct mandrill-rpc-envelope-meta) 'op-name-buf)))
      (make-rpc-envelope-meta
       :kind kind
       :version version
       :sequence sequence
       :call-id (%read-fixed-utf8-field cid-ptr (min call-id-len +mandrill-rpc-meta-buf-len+))
       :op-name (%read-fixed-utf8-field op-ptr  (min op-name-len  +mandrill-rpc-meta-buf-len+))
       :payload-len payload-len))))

;; ===========================================================================
;; Public Group A Wrappers (32)
;; ===========================================================================

(defun get-engines-a-stats (runtime)
  "Return `(values status engines-a-stats)`."
  (cffi:with-foreign-object (st-ptr '(:struct mandrill-engines-a-stats))
    (let ((st (%engines-a-stats runtime st-ptr)))
      (if (= st +mandrill-status-ok+)
          (values st (%unpack-engines-a-stats st-ptr))
          (values st nil)))))

(defun stm-create (runtime &optional cfg)
  "Create an opt-in STM engine handle. CFG may be NIL (Rust defaults) or an `stm-config` struct."
  (if (null cfg)
      (with-out-scalar (out-h :uint64)
        (%stm-create runtime (cffi:null-pointer) out-h))
      (cffi:with-foreign-object (cfg-ptr '(:struct mandrill-stm-config))
        (set-foreign-slots! cfg-ptr mandrill-stm-config
          (max-cells (stm-config-max-cells cfg))
          (max-reads (stm-config-max-reads cfg))
          (max-writes (stm-config-max-writes cfg))
          (max-journals (stm-config-max-journals cfg))
          (max-retry-waiters (stm-config-max-retry-waiters cfg))
          (value-slots (stm-config-value-slots cfg))
          (queue-items (stm-config-queue-items cfg))
          (queue-snapshots (stm-config-queue-snapshots cfg))
          (queue-items-per-snapshot (stm-config-queue-items-per-snapshot cfg))
          (max-conflicts (stm-config-max-conflicts cfg)))
        (with-out-scalar (out-h :uint64)
          (%stm-create runtime cfg-ptr out-h)))))

(defun stm-destroy (runtime handle)
  (%stm-destroy runtime handle))

(defun stm-ref-create (runtime handle initial-val)
  (with-bytes-foreign-slice (p l initial-val)
    (with-out-scalar (out-id :uint64)
      (%stm-ref-create runtime handle p l out-id))))

(defun stm-ref-get (runtime handle ref-id &key (capacity 0) (as-string nil))
  "Return `(values status version value)`."
  (cffi:with-foreign-object (out-ver :uint64)
    (setf (cffi:mem-ref out-ver :uint64) 0)
    (multiple-value-bind (st val)
        (call-with-resizable-out-decoded capacity as-string
          (lambda (out-ptr out-cap out-len)
            (%stm-ref-get runtime handle ref-id out-ver out-ptr out-cap out-len)))
      (if (= st +mandrill-status-ok+)
          (values st (cffi:mem-ref out-ver :uint64) val)
          (values st 0 nil)))))

(defun stm-tx-commit (runtime handle reads writes)
  "Execute an atomic STM commit. READS is a list of `(ref-id . expected-ver)` cons cells;
WRITES is a list of `(ref-id . bytes-or-string)` cons cells. Returns `(values status committed-p)`."
  (let ((n-reads (length reads))
        (n-writes (length writes))
        (scratch-entries nil))
    (flet ((invoke (r-ptr w-ptr)
             (multiple-value-bind (st flag)
                 (with-out-scalar (out-c :uint32)
                   (%stm-tx-commit runtime handle r-ptr n-reads w-ptr n-writes out-c))
               (if (= st +mandrill-status-ok+)
                   (values st (not (zerop flag)))
                   (values st nil)))))
      (unwind-protect
           (let ((r-ptr (if (zerop n-reads)
                            (cffi:null-pointer)
                            (let ((arr (cffi:foreign-alloc '(:struct mandrill-stm-read-entry) :count n-reads)))
                              (push (cons :arr arr) scratch-entries)
                              (loop for idx from 0
                                    for (rid . ever) in reads
                                    do (let ((e (cffi:mem-aptr arr '(:struct mandrill-stm-read-entry) idx)))
                                         (set-foreign-slots! e mandrill-stm-read-entry
                                           (ref-id rid)
                                           (expected-ver ever))))
                              arr)))
                 (w-ptr (if (zerop n-writes)
                            (cffi:null-pointer)
                            (let ((arr (cffi:foreign-alloc '(:struct mandrill-stm-write-entry) :count n-writes)))
                              (push (cons :arr arr) scratch-entries)
                              (loop for idx from 0
                                    for (rid . payload) in writes
                                    do (let* ((e (cffi:mem-aptr arr '(:struct mandrill-stm-write-entry) idx))
                                              (oct (cond
                                                     ((null payload) nil)
                                                     ((stringp payload) (babel:string-to-octets payload :encoding :utf-8))
                                                     (t payload)))
                                              (len (if oct (length oct) 0))
                                              (buf (when (plusp len)
                                                     (let ((b (acquire-scratch-buffer len)))
                                                       (push (cons :buf b) scratch-entries)
                                                       (copy-octets-to-foreign oct (car b) len)
                                                       (car b)))))
                                         (set-foreign-slots! e mandrill-stm-write-entry
                                           (ref-id rid)
                                           (:slice value (or buf (cffi:null-pointer)) len))))
                              arr))))
             (invoke r-ptr w-ptr))
        (dolist (item scratch-entries)
          (if (eq (car item) :buf)
              (release-scratch-buffer (cdr item))
              (cffi:foreign-free (cdr item))))))))

(defun stm-queue-offer (runtime handle item)
  (with-bytes-foreign-slice (p l item)
    (%stm-queue-offer runtime handle p l)))

(defun stm-queue-take (runtime handle &key (capacity 256) (as-string nil))
  "Dequeue one item from `handle`'s `PreparedTxQueue`. Uses explicit positive CAPACITY (default 256)."
  (call-with-resizable-out-decoded capacity as-string
    (lambda (out-ptr out-cap out-len)
      (%stm-queue-take runtime handle out-ptr out-cap out-len))))

(defun persist-kv-create (runtime &optional cfg)
  "Create an opt-in `PreparedMemoryKeyValueStore` handle. CFG may be NIL or a `persist-kv-config`."
  (if (null cfg)
      (with-out-scalar (out-h :uint64)
        (%persist-kv-create runtime (cffi:null-pointer) out-h))
      (cffi:with-foreign-object (cfg-ptr '(:struct mandrill-persist-kv-config))
        (set-foreign-slots! cfg-ptr mandrill-persist-kv-config
          (entries (persist-kv-config-entries cfg))
          (key-slots (persist-kv-config-key-slots cfg))
          (key-bytes (persist-kv-config-key-bytes cfg))
          (value-slots (persist-kv-config-value-slots cfg))
          (value-bytes (persist-kv-config-value-bytes cfg))
          (batches (persist-kv-config-batches cfg))
          (keys-per-batch (persist-kv-config-keys-per-batch cfg))
          (pad 0))
        (with-out-scalar (out-h :uint64)
          (%persist-kv-create runtime cfg-ptr out-h)))))

(defun persist-kv-destroy (runtime handle)
  (%persist-kv-destroy runtime handle))

(defun persist-kv-put (runtime handle key val &key (ttl-ms 0))
  "Return `(values status rev)`."
  (with-foreign-slices ((kp kl key :bytes) (vp vl val :bytes))
    (with-out-scalar (out-rev :uint64)
      (%persist-kv-put runtime handle kp kl vp vl ttl-ms out-rev))))

(defun persist-kv-get (runtime handle key &key (capacity 0) (as-string nil))
  "Return `(values status rev value)`."
  (with-bytes-foreign-slice (kp kl key)
    (cffi:with-foreign-object (out-rev :uint64)
      (setf (cffi:mem-ref out-rev :uint64) 0)
      (multiple-value-bind (st val)
          (call-with-resizable-out-decoded capacity as-string
            (lambda (out-ptr out-cap out-len)
              (%persist-kv-get runtime handle kp kl out-rev out-ptr out-cap out-len)))
        (if (= st +mandrill-status-ok+)
            (values st (cffi:mem-ref out-rev :uint64) val)
            (values st 0 nil))))))

(defun persist-kv-cas (runtime handle key expected-rev new-val &key (ttl-ms 0))
  "Return `(values status new-rev swapped-p)`."
  (with-foreign-slices ((kp kl key :bytes) (vp vl new-val :bytes))
    (cffi:with-foreign-objects ((out-rev :uint64) (out-swapped :uint32))
      (setf (cffi:mem-ref out-rev :uint64) 0
            (cffi:mem-ref out-swapped :uint32) 0)
      (let ((st (%persist-kv-cas runtime handle kp kl expected-rev vp vl ttl-ms out-rev out-swapped)))
        (if (= st +mandrill-status-ok+)
            (values st
                    (cffi:mem-ref out-rev :uint64)
                    (not (zerop (cffi:mem-ref out-swapped :uint32))))
            (values st 0 nil))))))

(defun persist-kv-remove (runtime handle key)
  (with-bytes-foreign-slice (kp kl key)
    (%persist-kv-remove runtime handle kp kl)))

(defun persist-kv-cleanup-expired (runtime handle)
  (with-out-scalar (out-rem :uint64)
    (%persist-kv-cleanup-expired runtime handle out-rem)))

(defun persist-queue-create (runtime capacity)
  (with-out-scalar (out-h :uint64)
    (%persist-queue-create runtime capacity out-h)))

(defun persist-queue-destroy (runtime handle)
  (%persist-queue-destroy runtime handle))

(defun persist-queue-offer (runtime handle payload)
  (with-bytes-foreign-slice (pp pl payload)
    (with-out-scalar (out-id :uint64)
      (%persist-queue-offer runtime handle pp pl out-id))))

(defun persist-queue-claim (runtime handle &key (capacity 0) (as-string nil))
  "Claim one ready message (non-mutating on underbudget). Returns `(values status claim-id claim-gen payload)`."
  (cffi:with-foreign-objects ((out-cid :uint64) (out-gen :uint64))
    (setf (cffi:mem-ref out-cid :uint64) 0
          (cffi:mem-ref out-gen :uint64) 0)
    (multiple-value-bind (st payload)
        (call-with-resizable-out-decoded capacity as-string
          (lambda (out-ptr out-cap out-len)
            (%persist-queue-claim runtime handle out-cid out-gen out-ptr out-cap out-len)))
      (if (= st +mandrill-status-ok+)
          (values st
                  (cffi:mem-ref out-cid :uint64)
                  (cffi:mem-ref out-gen :uint64)
                  payload)
          (values st 0 0 nil)))))

(defun persist-queue-settle (runtime handle claim-id claim-gen action)
  (%persist-queue-settle runtime handle claim-id claim-gen action))

(defun ratelimit-create (runtime limit window-ms &key (min-limit 0) (max-limit 0))
  (with-out-scalar (out-h :uint64)
    (%ratelimit-create runtime limit window-ms min-limit max-limit out-h)))

(defun ratelimit-destroy (runtime handle)
  (%ratelimit-destroy runtime handle))

(defun ratelimit-check (runtime handle key)
  "Return `(values status allowed-p remaining)`."
  (with-bytes-foreign-slice (kp kl key)
    (cffi:with-foreign-objects ((out-allowed :uint32) (out-rem :uint64))
      (setf (cffi:mem-ref out-allowed :uint32) 0
            (cffi:mem-ref out-rem :uint64) 0)
      (let ((st (%ratelimit-check runtime handle kp kl out-allowed out-rem)))
        (if (= st +mandrill-status-ok+)
            (values st
                    (not (zerop (cffi:mem-ref out-allowed :uint32)))
                    (cffi:mem-ref out-rem :uint64))
            (values st nil 0))))))

(defun ratelimit-feedback (runtime handle key signal)
  "Return `(values status new-limit)`."
  (with-bytes-foreign-slice (kp kl key)
    (with-out-scalar (out-lim :uint64)
      (%ratelimit-feedback runtime handle kp kl signal out-lim))))

(defun workflow-engine-create (runtime max-steps max-history)
  (with-out-scalar (out-h :uint64)
    (%workflow-engine-create runtime max-steps max-history out-h)))

(defun workflow-engine-destroy (runtime handle)
  (%workflow-engine-destroy runtime handle))

(defun workflow-run (runtime handle run-id payload &key (fail-step 0) (capacity 4096))
  "Execute or replay a durable workflow run (ACL2 Domain 9: writable pre-allocated output buffer).
Returns `(values status wf-status exec-count result-string)`."
  (with-foreign-slices ((rp rl run-id) (pp pl payload))
    (cffi:with-foreign-objects ((out-wfs :uint32) (out-exec :uint32))
      (setf (cffi:mem-ref out-wfs :uint32) 0
            (cffi:mem-ref out-exec :uint32) 0)
      (multiple-value-bind (st res)
          (call-with-resizable-out-string capacity
            (lambda (out-ptr out-cap out-len)
              (%workflow-run runtime handle rp rl pp pl fail-step
                             out-wfs out-exec out-ptr out-cap out-len)))
        (if (= st +mandrill-status-ok+)
            (values st
                    (cffi:mem-ref out-wfs :uint32)
                    (cffi:mem-ref out-exec :uint32)
                    res)
            (values st 0 0 nil))))))

(defun cluster-create (runtime shard-count)
  (with-out-scalar (out-h :uint64)
    (%cluster-create runtime shard-count out-h)))

(defun cluster-destroy (runtime handle)
  (%cluster-destroy runtime handle))

(defun cluster-lease-acquire (runtime handle entity-type entity-id owner ttl-ms)
  (with-foreign-slices ((tp tl entity-type) (ip il entity-id) (op ol owner))
    (with-out-scalar (out-gen :uint64)
      (%cluster-lease-acquire runtime handle tp tl ip il op ol ttl-ms out-gen))))

(defun cluster-lease-check (runtime handle entity-type entity-id generation &key (now-ms 0))
  "Return `(values status valid-p)`."
  (with-foreign-slices ((tp tl entity-type) (ip il entity-id))
    (multiple-value-bind (st flag)
        (with-out-scalar (out-v :uint32)
          (%cluster-lease-check runtime handle tp tl ip il generation now-ms out-v))
      (if (= st +mandrill-status-ok+)
          (values st (not (zerop flag)))
          (values st nil)))))

(defun cluster-dispatch (runtime handle entity-type entity-id generation payload
                         &key (capacity 0) (as-string nil))
  (with-foreign-slices ((tp tl entity-type) (ip il entity-id) (pp pl payload :bytes))
    (call-with-resizable-out-decoded capacity as-string
      (lambda (out-ptr out-cap out-len)
        (%cluster-dispatch runtime handle tp tl ip il generation pp pl
                           out-ptr out-cap out-len)))))

;; ===========================================================================
;; Public Group B Wrappers (22)
;; ===========================================================================

(defun get-engines-b-stats (runtime)
  "Return `(values status engines-b-stats)`."
  (cffi:with-foreign-object (st-ptr '(:struct mandrill-engines-b-stats))
    (let ((st (%engines-b-stats runtime st-ptr)))
      (if (= st +mandrill-status-ok+)
          (values st (%unpack-engines-b-stats st-ptr))
          (values st nil)))))

(defun eventlog-create (runtime max-events)
  (with-out-scalar (out-h :uint64)
    (%eventlog-create runtime max-events out-h)))

(defun eventlog-destroy (runtime handle)
  (%eventlog-destroy runtime handle))

(defun eventlog-append (runtime handle event-id event-type payload)
  "Return `(values status seq deduplicated-p)`."
  (with-foreign-slices ((ip il event-id) (tp tl event-type) (pp pl payload :bytes))
    (cffi:with-foreign-objects ((out-seq :uint64) (out-dup :uint32))
      (setf (cffi:mem-ref out-seq :uint64) 0
            (cffi:mem-ref out-dup :uint32) 0)
      (let ((st (%eventlog-append runtime handle ip il tp tl pp pl out-seq out-dup)))
        (if (= st +mandrill-status-ok+)
            (values st
                    (cffi:mem-ref out-seq :uint64)
                    (not (zerop (cffi:mem-ref out-dup :uint32))))
            (values st 0 nil))))))

(defun eventlog-read-from (runtime handle from-seq max-items &key (capacity 0))
  "Return `(values status packed-octets)`."
  (call-with-resizable-out-bytes capacity
    (lambda (out-ptr out-cap out-len)
      (%eventlog-read-from runtime handle from-seq max-items out-ptr out-cap out-len))))

(defun eventlog-projection-advance (runtime handle proj-name target-seq)
  (with-utf8-foreign-slice (np nl proj-name)
    (with-out-scalar (out-cp :uint64)
      (%eventlog-projection-advance runtime handle np nl target-seq out-cp))))

(defun eventlog-compact (runtime handle compact-up-to min-retained-seq has-permit)
  (with-out-scalar (out-rem 'mandrill-usize)
    (%eventlog-compact runtime handle compact-up-to min-retained-seq
                       (if has-permit 1 0) out-rem)))

(defun rpc-create (runtime max-payload-bytes max-inflight)
  (with-out-scalar (out-h :uint64)
    (%rpc-create runtime max-payload-bytes max-inflight out-h)))

(defun rpc-destroy (runtime handle)
  (%rpc-destroy runtime handle))

(defun rpc-encode-envelope (runtime handle kind version call-id op-name payload &key (capacity 0))
  "Return `(values status wire-octets)`."
  (with-foreign-slices ((cp cl call-id) (op ol op-name) (pp pl payload :bytes))
    (call-with-resizable-out-bytes capacity
      (lambda (out-ptr out-cap out-len)
        (%rpc-encode-envelope runtime handle kind version cp cl op ol pp pl
                              out-ptr out-cap out-len)))))

(defun rpc-decode-envelope (runtime handle wire-bytes &key (capacity 0) (as-string nil))
  "Return `(values status rpc-envelope-meta payload)`."
  (with-bytes-foreign-slice (wp wl wire-bytes)
    (cffi:with-foreign-object (meta-ptr '(:struct mandrill-rpc-envelope-meta))
      (multiple-value-bind (st payload)
          (call-with-resizable-out-decoded capacity as-string
            (lambda (out-ptr out-cap out-len)
              (%rpc-decode-envelope runtime handle wp wl meta-ptr
                                    out-ptr out-cap out-len)))
        (if (= st +mandrill-status-ok+)
            (values st (%unpack-rpc-envelope-meta meta-ptr) payload)
            (values st nil nil))))))

(defun rpc-call-inprocess (runtime handle op-name payload &key (capacity 0) (as-string nil))
  (with-foreign-slices ((op ol op-name) (pp pl payload :bytes))
    (call-with-resizable-out-decoded capacity as-string
      (lambda (out-ptr out-cap out-len)
        (%rpc-call-inprocess runtime handle op ol pp pl out-ptr out-cap out-len)))))

(defun rpc-stream-cancel (runtime handle call-id)
  "Return `(values status cancelled-p)`."
  (with-utf8-foreign-slice (cp cl call-id)
    (multiple-value-bind (st flag)
        (with-out-scalar (out-c :uint32)
          (%rpc-stream-cancel runtime handle cp cl out-c))
      (if (= st +mandrill-status-ok+)
          (values st (not (zerop flag)))
          (values st nil)))))

(defun reactivity-create (runtime max-keys max-depth)
  (with-out-scalar (out-h :uint64)
    (%reactivity-create runtime max-keys max-depth out-h)))

(defun reactivity-destroy (runtime handle)
  (%reactivity-destroy runtime handle))

(defun reactivity-atom-set (runtime handle key val)
  (with-foreign-slices ((kp kl key) (vp vl val :bytes))
    (with-out-scalar (out-rev :uint64)
      (%reactivity-atom-set runtime handle kp kl vp vl out-rev))))

(defun reactivity-atom-get (runtime handle key &key (capacity 0) (as-string nil))
  "Return `(values status rev value)`."
  (with-utf8-foreign-slice (kp kl key)
    (cffi:with-foreign-object (out-rev :uint64)
      (setf (cffi:mem-ref out-rev :uint64) 0)
      (multiple-value-bind (st val)
          (call-with-resizable-out-decoded capacity as-string
            (lambda (out-ptr out-cap out-len)
              (%reactivity-atom-get runtime handle kp kl out-rev out-ptr out-cap out-len)))
        (if (= st +mandrill-status-ok+)
            (values st (cffi:mem-ref out-rev :uint64) val)
            (values st 0 nil))))))

(defun reactivity-invalidate (runtime handle key)
  (with-utf8-foreign-slice (kp kl key)
    (with-out-scalar (out-rev :uint64)
      (%reactivity-invalidate runtime handle kp kl out-rev))))

(defun reactivity-hydrate (runtime handle key hydrated-val policy &key (capacity 0) (as-string nil))
  (with-foreign-slices ((kp kl key) (hp hl hydrated-val :bytes))
    (call-with-resizable-out-decoded capacity as-string
      (lambda (out-ptr out-cap out-len)
        (%reactivity-hydrate runtime handle kp kl hp hl policy
                             out-ptr out-cap out-len)))))

(defun schedule-eval (runtime attempt max-attempts base-delay-ms)
  "Return `(values status allowed-p delay-ms)`."
  (cffi:with-foreign-objects ((out-allowed :uint32) (out-delay :uint64))
    (setf (cffi:mem-ref out-allowed :uint32) 0
          (cffi:mem-ref out-delay :uint64) 0)
    (let ((st (%schedule-eval runtime attempt max-attempts base-delay-ms out-allowed out-delay)))
      (if (= st +mandrill-status-ok+)
          (values st
                  (not (zerop (cffi:mem-ref out-allowed :uint32)))
                  (cffi:mem-ref out-delay :uint64))
          (values st nil 0)))))

(defun resolver-batch-dedup (runtime keys-packed &key (capacity 0))
  "Return `(values status unique-count dedup-packed-octets)`."
  (with-bytes-foreign-slice (kp kl keys-packed)
    (cffi:with-foreign-object (out-cnt 'mandrill-usize)
      (setf (cffi:mem-ref out-cnt 'mandrill-usize) 0)
      (multiple-value-bind (st octets)
          (call-with-resizable-out-bytes capacity
            (lambda (out-ptr out-cap out-len)
              (%resolver-batch-dedup runtime kp kl out-cnt out-ptr out-cap out-len)))
        (if (= st +mandrill-status-ok+)
            (values st (cffi:mem-ref out-cnt 'mandrill-usize) octets)
            (values st 0 nil))))))

(defun service-job-exec (runtime mode payload &key (capacity 0) (as-string nil))
  (with-bytes-foreign-slice (pp pl payload)
    (call-with-resizable-out-decoded capacity as-string
      (lambda (out-ptr out-cap out-len)
        (%service-job-exec runtime mode pp pl out-ptr out-cap out-len)))))
