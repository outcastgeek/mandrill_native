;;;; CFFI bindings for Phase R10 `crates/effect` regional `Prepared*` concurrency,
;;;; pub/sub, callback pub/sub, watch, semaphore, gate, partitioned semaphore,
;;;; deferred, latch, atomic/synchronized/subscription refs, scoped `Pool`,
;;;; `PreparedStream`, `HttpTransport` settlement/loopback, and outbound
;;;; `WebSocketTransport` client (`crates/mandrill_runtime/src/c_api_effect_concurrency.rs`).

(in-package #:mandrill-ffi)

;; ===========================================================================
;; Raw C-ABI Entrypoints (82 functions matching `c_api_effect_concurrency.rs`)
;; ===========================================================================

;; 1. `PreparedQueue<Vec<u8>>` (7)
(def-rt-cfun "mandrill_effect_queue_create" %effect-queue-create
  ((runtime :pointer) (capacity mandrill-usize) (producers mandrill-usize)
   (takers mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_queue_offer" %effect-queue-offer
  ((runtime :pointer) (id :uint64) (data-ptr :pointer) (data-len mandrill-usize)
   (timeout-ms :uint64)))

(def-rt-cfun "mandrill_effect_queue_take" %effect-queue-take
  ((runtime :pointer) (id :uint64) (timeout-ms :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_queue_size" %effect-queue-size
  ((runtime :pointer) (id :uint64) (out-size :pointer)))

(def-rt-cfun "mandrill_effect_queue_rearm" %effect-queue-rearm
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_queue_shutdown" %effect-queue-shutdown
  ((runtime :pointer) (id :uint64) (mode :uint32)))

(def-rt-cfun "mandrill_effect_queue_destroy" %effect-queue-destroy
  ((runtime :pointer) (id :uint64)))

;; 2. `PreparedPubSub<Vec<u8>>` & `PreparedCallbackPubSub<Vec<u8>>` (8 + 4 = 12)
(def-rt-cfun "mandrill_effect_pubsub_create" %effect-pubsub-create
  ((runtime :pointer) (capacity mandrill-usize) (overflow-raw :uint32)
   (replay-len mandrill-usize) (retain-current :uint32)
   (publishers mandrill-usize) (subscribers mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_pubsub_subscribe" %effect-pubsub-subscribe
  ((runtime :pointer) (id :uint64) (out-sub-id :pointer)))

(def-rt-cfun "mandrill_effect_pubsub_subscribe_current" %effect-pubsub-subscribe-current
  ((runtime :pointer) (id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer) (out-sub-id :pointer)))

(def-rt-cfun "mandrill_effect_pubsub_publish" %effect-pubsub-publish
  ((runtime :pointer) (id :uint64) (data-ptr :pointer) (data-len mandrill-usize)
   (timeout-ms :uint64) (out-delivered :pointer) (out-dropped :pointer)))

(def-rt-cfun "mandrill_effect_pubsub_sub_take" %effect-pubsub-sub-take
  ((runtime :pointer) (sub-id :uint64) (timeout-ms :uint64)
   (out-kind :pointer) (out-lagged :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_pubsub_sub_close" %effect-pubsub-sub-close
  ((runtime :pointer) (sub-id :uint64)))

(def-rt-cfun "mandrill_effect_pubsub_shutdown" %effect-pubsub-shutdown
  ((runtime :pointer) (id :uint64) (mode :uint32) (out-first :pointer)))

(def-rt-cfun "mandrill_effect_pubsub_destroy" %effect-pubsub-destroy
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_callback_pubsub_create" %effect-callback-pubsub-create
  ((runtime :pointer) (capacity mandrill-usize) (overflow-raw :uint32)
   (replay-len mandrill-usize) (contention-raw :uint32)
   (subscribers mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_callback_pubsub_try_publish" %effect-callback-pubsub-try-publish
  ((runtime :pointer) (id :uint64) (data-ptr :pointer) (data-len mandrill-usize)
   (out-status :pointer) (out-delivered :pointer) (out-dropped :pointer)))

(def-rt-cfun "mandrill_effect_callback_pubsub_subscribe" %effect-callback-pubsub-subscribe
  ((runtime :pointer) (id :uint64) (out-sub-id :pointer)))

(def-rt-cfun "mandrill_effect_callback_pubsub_destroy" %effect-callback-pubsub-destroy
  ((runtime :pointer) (id :uint64)))

;; 3. `PreparedWatchPool<Vec<u8>>` (5)
(def-rt-cfun "mandrill_effect_watch_create" %effect-watch-create
  ((runtime :pointer) (receivers mandrill-usize) (versions mandrill-usize)
   (init-ptr :pointer) (init-len mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_watch_publish" %effect-watch-publish
  ((runtime :pointer) (id :uint64) (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_watch_borrow" %effect-watch-borrow
  ((runtime :pointer) (id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_watch_changed" %effect-watch-changed
  ((runtime :pointer) (id :uint64) (timeout-ms :uint64)))

(def-rt-cfun "mandrill_effect_watch_destroy" %effect-watch-destroy
  ((runtime :pointer) (id :uint64)))

;; 4. `PreparedSemaphore` & `PreparedGate` (8 + 4 = 12)
(def-rt-cfun "mandrill_effect_semaphore_create" %effect-semaphore-create
  ((runtime :pointer) (capacity mandrill-usize) (initial mandrill-usize)
   (waiters mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_semaphore_available" %effect-semaphore-available
  ((runtime :pointer) (id :uint64) (out-available :pointer)))

(def-rt-cfun "mandrill_effect_semaphore_try_acquire" %effect-semaphore-try-acquire
  ((runtime :pointer) (id :uint64) (count mandrill-usize) (out-permit-id :pointer)))

(def-rt-cfun "mandrill_effect_semaphore_acquire" %effect-semaphore-acquire
  ((runtime :pointer) (id :uint64) (count mandrill-usize) (timeout-ms :uint64)
   (out-permit-id :pointer)))

(def-rt-cfun "mandrill_effect_semaphore_permit_release" %effect-semaphore-permit-release
  ((runtime :pointer) (permit-id :uint64)))

(def-rt-cfun "mandrill_effect_semaphore_add_permits" %effect-semaphore-add-permits
  ((runtime :pointer) (id :uint64) (count mandrill-usize)))

(def-rt-cfun "mandrill_effect_semaphore_close" %effect-semaphore-close
  ((runtime :pointer) (id :uint64) (out-first :pointer)))

(def-rt-cfun "mandrill_effect_semaphore_destroy" %effect-semaphore-destroy
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_gate_create" %effect-gate-create
  ((runtime :pointer) (waiters mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_gate_enter" %effect-gate-enter
  ((runtime :pointer) (id :uint64) (timeout-ms :uint64) (out-permit-id :pointer)))

(def-rt-cfun "mandrill_effect_gate_close" %effect-gate-close
  ((runtime :pointer) (id :uint64) (out-first :pointer)))

(def-rt-cfun "mandrill_effect_gate_destroy" %effect-gate-destroy
  ((runtime :pointer) (id :uint64)))

;; 5. `PreparedPartitionedSemaphore<String>` (5)
(def-rt-cfun "mandrill_effect_part_sem_create" %effect-part-sem-create
  ((runtime :pointer) (cap-per-part mandrill-usize) (partitions mandrill-usize)
   (waiters-per-part mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_part_sem_try_acquire" %effect-part-sem-try-acquire
  ((runtime :pointer) (id :uint64) (key-ptr :pointer) (key-len mandrill-usize)
   (count mandrill-usize) (out-permit-id :pointer)))

(def-rt-cfun "mandrill_effect_part_sem_prune_idle" %effect-part-sem-prune-idle
  ((runtime :pointer) (id :uint64) (out-pruned :pointer)))

(def-rt-cfun "mandrill_effect_part_sem_close" %effect-part-sem-close
  ((runtime :pointer) (id :uint64) (out-first :pointer)))

(def-rt-cfun "mandrill_effect_part_sem_destroy" %effect-part-sem-destroy
  ((runtime :pointer) (id :uint64)))

;; 6. `PreparedDeferred` & `PreparedLatch` (5 + 5 = 10)
(def-rt-cfun "mandrill_effect_deferred_create" %effect-deferred-create
  ((runtime :pointer) (listeners mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_deferred_publish" %effect-deferred-publish
  ((runtime :pointer) (id :uint64) (status-code :int32)
   (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_deferred_try_take" %effect-deferred-try-take
  ((runtime :pointer) (id :uint64)
   (out-ready :pointer) (out-status :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_deferred_wait" %effect-deferred-wait
  ((runtime :pointer) (id :uint64) (timeout-ms :uint64) (out-status :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_deferred_destroy" %effect-deferred-destroy
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_latch_create" %effect-latch-create
  ((runtime :pointer) (capacity mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_latch_open" %effect-latch-open
  ((runtime :pointer) (id :uint64) (out-first :pointer)))

(def-rt-cfun "mandrill_effect_latch_wait" %effect-latch-wait
  ((runtime :pointer) (id :uint64) (timeout-ms :uint64)))

(def-rt-cfun "mandrill_effect_latch_reset" %effect-latch-reset
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_latch_destroy" %effect-latch-destroy
  ((runtime :pointer) (id :uint64)))

;; 7. `PreparedAtomicRef`, `PreparedSynchronizedRef`, `PreparedSubscriptionRef` (5 + 4 + 5 = 14)
(def-rt-cfun "mandrill_effect_atomic_ref_create" %effect-atomic-ref-create
  ((runtime :pointer) (init-ptr :pointer) (init-len mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_atomic_ref_get" %effect-atomic-ref-get
  ((runtime :pointer) (id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_atomic_ref_set" %effect-atomic-ref-set
  ((runtime :pointer) (id :uint64) (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_atomic_ref_swap" %effect-atomic-ref-swap
  ((runtime :pointer) (id :uint64) (data-ptr :pointer) (data-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_atomic_ref_destroy" %effect-atomic-ref-destroy
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_sync_ref_create" %effect-sync-ref-create
  ((runtime :pointer) (versions mandrill-usize) (waiters mandrill-usize)
   (init-ptr :pointer) (init-len mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_sync_ref_read" %effect-sync-ref-read
  ((runtime :pointer) (id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_sync_ref_update" %effect-sync-ref-update
  ((runtime :pointer) (id :uint64) (data-ptr :pointer) (data-len mandrill-usize)
   (timeout-ms :uint64) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_sync_ref_destroy" %effect-sync-ref-destroy
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_sub_ref_create" %effect-sub-ref-create
  ((runtime :pointer) (capacity mandrill-usize) (overflow-raw :uint32)
   (subscribers mandrill-usize)
   (init-ptr :pointer) (init-len mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_sub_ref_read" %effect-sub-ref-read
  ((runtime :pointer) (id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_sub_ref_set" %effect-sub-ref-set
  ((runtime :pointer) (id :uint64) (data-ptr :pointer) (data-len mandrill-usize)
   (timeout-ms :uint64) (out-delivered :pointer) (out-dropped :pointer)))

(def-rt-cfun "mandrill_effect_sub_ref_subscribe" %effect-sub-ref-subscribe
  ((runtime :pointer) (id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer) (out-sub-id :pointer)))

(def-rt-cfun "mandrill_effect_sub_ref_destroy" %effect-sub-ref-destroy
  ((runtime :pointer) (id :uint64)))

;; 8. Scoped `Pool` & `PreparedStream` (6 + 1 = 7)
(def-rt-cfun "mandrill_effect_pool_create" %effect-pool-create
  ((runtime :pointer) (capacity mandrill-usize) (idle-ttl-ms :uint64) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_pool_acquire" %effect-pool-acquire
  ((runtime :pointer) (id :uint64) (out-lease-id :pointer) (out-token :pointer)))

(def-rt-cfun "mandrill_effect_pool_lease_release" %effect-pool-lease-release
  ((runtime :pointer) (lease-id :uint64)))

(def-rt-cfun "mandrill_effect_pool_lease_discard" %effect-pool-lease-discard
  ((runtime :pointer) (lease-id :uint64)))

(def-rt-cfun "mandrill_effect_pool_shutdown" %effect-pool-shutdown
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_pool_destroy" %effect-pool-destroy
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_stream_rechunk_and_fold" %effect-stream-rechunk-and-fold
  ((runtime :pointer) (chunks-ptr :pointer) (chunk-count mandrill-usize)
   (batch-size mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; 9. `HttpTransport` Settlement / Loopback & Outbound `WebSocketTransport` (3 + 7 = 10)
(def-rt-cfun "mandrill_effect_http_transport_pending_inspect" %effect-http-transport-pending-inspect
  ((runtime :pointer) (op-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_http_transport_settle_pending" %effect-http-transport-settle-pending
  ((runtime :pointer) (op-id :uint64) (status-code :uint16)
   (headers-ptr :pointer) (header-count mandrill-usize)
   (body-ptr :pointer) (body-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_http_transport_complete_loopback" %effect-http-transport-complete-loopback
  ((runtime :pointer) (op-id :uint64)))

(def-rt-cfun "mandrill_effect_ws_client_connect" %effect-ws-client-connect
  ((runtime :pointer) (op-id :uint64)
   (uri-ptr :pointer) (uri-len mandrill-usize)
   (subprotocols-ptr :pointer) (subprotocol-count mandrill-usize)
   (max-message-bytes mandrill-usize) (receive-buffer-bytes mandrill-usize)
   (close-timeout-ms :uint64) (out-conn-id :pointer)))

(def-rt-cfun "mandrill_effect_ws_client_send" %effect-ws-client-send
  ((runtime :pointer) (conn-id :uint64) (kind :uint32)
   (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_ws_client_recv" %effect-ws-client-recv
  ((runtime :pointer) (conn-id :uint64) (timeout-ms :uint64)
   (out-kind :pointer) (out-close-code :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_ws_client_close" %effect-ws-client-close
  ((runtime :pointer) (conn-id :uint64) (code :uint16)
   (reason-ptr :pointer) (reason-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_ws_client_subprotocol" %effect-ws-client-subprotocol
  ((runtime :pointer) (conn-id :uint64) (out-has-proto :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_ws_client_peer_push" %effect-ws-client-peer-push
  ((runtime :pointer) (conn-id :uint64) (kind :uint32) (is-end :uint32)
   (close-code :uint16) (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_ws_client_release" %effect-ws-client-release
  ((runtime :pointer) (conn-id :uint64)))

;; ===========================================================================
;; Public High-Level Wrappers
;; ===========================================================================

(defun %call-single-shot-out-decoded (capacity as-string fn)
  "Invoke a single-shot mutating FFI endpoint with explicit positive CAPACITY (zero retries)."
  (declare (type function fn))
  (let ((decoder (if as-string #'read-foreign-utf8-string #'read-foreign-octets)))
    (cffi:with-foreign-object (out-len-ptr 'mandrill-usize)
      (setf (cffi:mem-ref out-len-ptr 'mandrill-usize) 0)
      (with-foreign-out-buffer (out-ptr out-cap capacity)
        (let ((st (funcall fn out-ptr out-cap out-len-ptr)))
          (if (= st +mandrill-status-ok+)
              (values st (funcall decoder out-ptr (cffi:mem-ref out-len-ptr 'mandrill-usize)))
              (values st nil)))))))

(defun %probe-byte-length (probe-fn)
  "Probe current payload length via a non-mutating `out_cap = 0` FFI call."
  (declare (type function probe-fn))
  (cffi:with-foreign-object (out-len-ptr 'mandrill-usize)
    (setf (cffi:mem-ref out-len-ptr 'mandrill-usize) 0)
    (let ((st (funcall probe-fn (cffi:null-pointer) 0 out-len-ptr)))
      (if (or (= st +mandrill-status-ok+)
              (= st +mandrill-status-memory-underbudget+))
          (cffi:mem-ref out-len-ptr 'mandrill-usize)
          0))))

;; 1. `PreparedQueue<Vec<u8>>`
(defun effect-queue-create (runtime capacity producers takers)
  (with-out-scalar (out-id :uint64)
    (%effect-queue-create runtime capacity producers takers out-id)))

(defun effect-queue-offer (runtime id data &optional (timeout-ms 0))
  (with-bytes-foreign-slice (d-ptr d-len data)
    (%effect-queue-offer runtime id d-ptr d-len timeout-ms)))

(defun effect-queue-take (runtime id &key (timeout-ms 0) (capacity 0) (as-string nil))
  (call-with-resizable-out-decoded capacity as-string
    (lambda (out-ptr out-cap out-len)
      (%effect-queue-take runtime id timeout-ms out-ptr out-cap out-len))))

(defun effect-queue-size (runtime id)
  (with-out-scalar (out-size 'mandrill-usize)
    (%effect-queue-size runtime id out-size)))

(defun effect-queue-rearm (runtime id)
  (%effect-queue-rearm runtime id))

(defun effect-queue-shutdown (runtime id mode)
  (%effect-queue-shutdown runtime id mode))

(defun effect-queue-destroy (runtime id)
  (%effect-queue-destroy runtime id))

;; 2. `PreparedPubSub<Vec<u8>>` & `PreparedCallbackPubSub<Vec<u8>>`
(defun effect-pubsub-create (runtime capacity overflow-raw replay-len retain-current
                             publishers subscribers)
  (with-out-scalar (out-id :uint64)
    (%effect-pubsub-create
     runtime capacity overflow-raw replay-len (if retain-current 1 0)
     publishers subscribers out-id)))

(defun effect-pubsub-subscribe (runtime id)
  (with-out-scalar (out-sub-id :uint64)
    (%effect-pubsub-subscribe runtime id out-sub-id)))

(defun effect-pubsub-subscribe-current (runtime id &key (capacity 0) (as-string nil))
  "Return `(values status sub-id payload)`."
  (cffi:with-foreign-object (out-sub-id :uint64)
    (setf (cffi:mem-ref out-sub-id :uint64) 0)
    (multiple-value-bind (st payload)
        (call-with-resizable-out-decoded capacity as-string
          (lambda (out-ptr out-cap out-len)
            (%effect-pubsub-subscribe-current runtime id out-ptr out-cap out-len out-sub-id)))
      (if (= st +mandrill-status-ok+)
          (values st (cffi:mem-ref out-sub-id :uint64) payload)
          (values st 0 nil)))))

(defun effect-pubsub-publish (runtime id data &optional (timeout-ms 0))
  "Return `(values status delivered dropped)`."
  (with-bytes-foreign-slice (d-ptr d-len data)
    (cffi:with-foreign-objects ((out-del 'mandrill-usize) (out-drop 'mandrill-usize))
      (setf (cffi:mem-ref out-del 'mandrill-usize) 0
            (cffi:mem-ref out-drop 'mandrill-usize) 0)
      (let ((st (%effect-pubsub-publish runtime id d-ptr d-len timeout-ms out-del out-drop)))
        (if (= st +mandrill-status-ok+)
            (values st
                    (cffi:mem-ref out-del 'mandrill-usize)
                    (cffi:mem-ref out-drop 'mandrill-usize))
            (values st 0 0))))))

(defun effect-pubsub-sub-take (runtime sub-id &key (timeout-ms 0) (capacity 0) (as-string nil))
  "Return `(values status kind-code lagged payload)` (`kind-code`: `0=Item`, `1=Lagged`, `2=End`)."
  (cffi:with-foreign-objects ((out-kind :uint32) (out-lag 'mandrill-usize))
    (setf (cffi:mem-ref out-kind :uint32) 0
          (cffi:mem-ref out-lag 'mandrill-usize) 0)
    (multiple-value-bind (st payload)
        (call-with-resizable-out-decoded capacity as-string
          (lambda (out-ptr out-cap out-len)
            (%effect-pubsub-sub-take
             runtime sub-id timeout-ms out-kind out-lag out-ptr out-cap out-len)))
      (if (= st +mandrill-status-ok+)
          (let ((kind (cffi:mem-ref out-kind :uint32)))
            (values st kind (cffi:mem-ref out-lag 'mandrill-usize) (when (zerop kind) payload)))
          (values st 0 0 nil)))))

(defun effect-pubsub-sub-close (runtime sub-id)
  (%effect-pubsub-sub-close runtime sub-id))

(defun effect-pubsub-shutdown (runtime id mode)
  "Return `(values status first-p)`."
  (multiple-value-bind (st first)
      (with-out-scalar (out-first :uint32)
        (%effect-pubsub-shutdown runtime id mode out-first))
    (if (= st +mandrill-status-ok+)
        (values st (not (zerop first)))
        (values st nil))))

(defun effect-pubsub-destroy (runtime id)
  (%effect-pubsub-destroy runtime id))

(defun effect-callback-pubsub-create (runtime capacity overflow-raw replay-len
                                      contention-raw subscribers)
  (with-out-scalar (out-id :uint64)
    (%effect-callback-pubsub-create
     runtime capacity overflow-raw replay-len contention-raw subscribers out-id)))

(defun effect-callback-pubsub-try-publish (runtime id data)
  "Return `(values status pub-status-code delivered dropped)`."
  (with-bytes-foreign-slice (d-ptr d-len data)
    (cffi:with-foreign-objects ((out-pub :uint32) (out-del 'mandrill-usize) (out-drop 'mandrill-usize))
      (setf (cffi:mem-ref out-pub :uint32) 0
            (cffi:mem-ref out-del 'mandrill-usize) 0
            (cffi:mem-ref out-drop 'mandrill-usize) 0)
      (let ((st (%effect-callback-pubsub-try-publish
                 runtime id d-ptr d-len out-pub out-del out-drop)))
        (if (= st +mandrill-status-ok+)
            (values st
                    (cffi:mem-ref out-pub :uint32)
                    (cffi:mem-ref out-del 'mandrill-usize)
                    (cffi:mem-ref out-drop 'mandrill-usize))
            (values st 0 0 0))))))

(defun effect-callback-pubsub-subscribe (runtime id)
  (with-out-scalar (out-sub-id :uint64)
    (%effect-callback-pubsub-subscribe runtime id out-sub-id)))

(defun effect-callback-pubsub-destroy (runtime id)
  (%effect-callback-pubsub-destroy runtime id))

;; 3. `PreparedWatchPool<Vec<u8>>`
(defun effect-watch-create (runtime receivers versions initial)
  (with-bytes-foreign-slice (i-ptr i-len initial)
    (with-out-scalar (out-id :uint64)
      (%effect-watch-create runtime receivers versions i-ptr i-len out-id))))

(defun effect-watch-publish (runtime id data)
  (with-bytes-foreign-slice (d-ptr d-len data)
    (%effect-watch-publish runtime id d-ptr d-len)))

(defun effect-watch-borrow (runtime id &key (capacity 0) (as-string nil))
  (call-with-resizable-out-decoded capacity as-string
    (lambda (out-ptr out-cap out-len)
      (%effect-watch-borrow runtime id out-ptr out-cap out-len))))

(defun effect-watch-changed (runtime id &optional (timeout-ms 0))
  (%effect-watch-changed runtime id timeout-ms))

(defun effect-watch-destroy (runtime id)
  (%effect-watch-destroy runtime id))

;; 4. `PreparedSemaphore` & `PreparedGate`
(defun effect-semaphore-create (runtime capacity initial waiters)
  (with-out-scalar (out-id :uint64)
    (%effect-semaphore-create runtime capacity initial waiters out-id)))

(defun effect-semaphore-available (runtime id)
  (with-out-scalar (out-avail 'mandrill-usize)
    (%effect-semaphore-available runtime id out-avail)))

(defun effect-semaphore-try-acquire (runtime id count)
  (with-out-scalar (out-permit :uint64)
    (%effect-semaphore-try-acquire runtime id count out-permit)))

(defun effect-semaphore-acquire (runtime id count &optional (timeout-ms 0))
  (with-out-scalar (out-permit :uint64)
    (%effect-semaphore-acquire runtime id count timeout-ms out-permit)))

(defun effect-semaphore-permit-release (runtime permit-id)
  (%effect-semaphore-permit-release runtime permit-id))

(defun effect-semaphore-add-permits (runtime id count)
  (%effect-semaphore-add-permits runtime id count))

(defun effect-semaphore-close (runtime id)
  "Return `(values status first-p)`."
  (multiple-value-bind (st first)
      (with-out-scalar (out-first :uint32)
        (%effect-semaphore-close runtime id out-first))
    (if (= st +mandrill-status-ok+)
        (values st (not (zerop first)))
        (values st nil))))

(defun effect-semaphore-destroy (runtime id)
  (%effect-semaphore-destroy runtime id))

(defun effect-gate-create (runtime waiters)
  (with-out-scalar (out-id :uint64)
    (%effect-gate-create runtime waiters out-id)))

(defun effect-gate-enter (runtime id &optional (timeout-ms 0))
  (with-out-scalar (out-permit :uint64)
    (%effect-gate-enter runtime id timeout-ms out-permit)))

(defun effect-gate-close (runtime id)
  "Return `(values status first-p)`."
  (multiple-value-bind (st first)
      (with-out-scalar (out-first :uint32)
        (%effect-gate-close runtime id out-first))
    (if (= st +mandrill-status-ok+)
        (values st (not (zerop first)))
        (values st nil))))

(defun effect-gate-destroy (runtime id)
  (%effect-gate-destroy runtime id))

;; 5. `PreparedPartitionedSemaphore<String>`
(defun effect-part-sem-create (runtime cap-per-part partitions waiters-per-part)
  (with-out-scalar (out-id :uint64)
    (%effect-part-sem-create runtime cap-per-part partitions waiters-per-part out-id)))

(defun effect-part-sem-try-acquire (runtime id key count)
  (with-utf8-foreign-slice (k-ptr k-len key)
    (with-out-scalar (out-permit :uint64)
      (%effect-part-sem-try-acquire runtime id k-ptr k-len count out-permit))))

(defun effect-part-sem-prune-idle (runtime id)
  (with-out-scalar (out-pruned 'mandrill-usize)
    (%effect-part-sem-prune-idle runtime id out-pruned)))

(defun effect-part-sem-close (runtime id)
  "Return `(values status first-p)`."
  (multiple-value-bind (st first)
      (with-out-scalar (out-first :uint32)
        (%effect-part-sem-close runtime id out-first))
    (if (= st +mandrill-status-ok+)
        (values st (not (zerop first)))
        (values st nil))))

(defun effect-part-sem-destroy (runtime id)
  (%effect-part-sem-destroy runtime id))

;; 6. `PreparedDeferred` & `PreparedLatch`
(defun effect-deferred-create (runtime listeners)
  (with-out-scalar (out-id :uint64)
    (%effect-deferred-create runtime listeners out-id)))

(defun effect-deferred-publish (runtime id status-code data)
  (with-bytes-foreign-slice (d-ptr d-len data)
    (%effect-deferred-publish runtime id status-code d-ptr d-len)))

(defun effect-deferred-try-take (runtime id &key (capacity 0) (as-string nil))
  "Return `(values status ready-p exit-status payload)`."
  (cffi:with-foreign-objects ((out-ready :uint32) (out-st :int32))
    (setf (cffi:mem-ref out-ready :uint32) 0
          (cffi:mem-ref out-st :int32) 0)
    (multiple-value-bind (st payload)
        (call-with-resizable-out-decoded capacity as-string
          (lambda (out-ptr out-cap out-len)
            (%effect-deferred-try-take
             runtime id out-ready out-st out-ptr out-cap out-len)))
      (if (= st +mandrill-status-ok+)
          (let ((ready-p (not (zerop (cffi:mem-ref out-ready :uint32)))))
            (values st ready-p (cffi:mem-ref out-st :int32) (when ready-p payload)))
          (values st nil 0 nil)))))

(defun effect-deferred-wait (runtime id &key (timeout-ms 0) (capacity 0) (as-string nil))
  "Return `(values status exit-status payload)`."
  (cffi:with-foreign-object (out-st :int32)
    (setf (cffi:mem-ref out-st :int32) 0)
    (multiple-value-bind (st payload)
        (call-with-resizable-out-decoded capacity as-string
          (lambda (out-ptr out-cap out-len)
            (%effect-deferred-wait runtime id timeout-ms out-st out-ptr out-cap out-len)))
      (if (= st +mandrill-status-ok+)
          (values st (cffi:mem-ref out-st :int32) payload)
          (values st 0 nil)))))

(defun effect-deferred-destroy (runtime id)
  (%effect-deferred-destroy runtime id))

(defun effect-latch-create (runtime capacity)
  (with-out-scalar (out-id :uint64)
    (%effect-latch-create runtime capacity out-id)))

(defun effect-latch-open (runtime id)
  "Return `(values status first-p)`."
  (multiple-value-bind (st first)
      (with-out-scalar (out-first :uint32)
        (%effect-latch-open runtime id out-first))
    (if (= st +mandrill-status-ok+)
        (values st (not (zerop first)))
        (values st nil))))

(defun effect-latch-wait (runtime id &optional (timeout-ms 0))
  (%effect-latch-wait runtime id timeout-ms))

(defun effect-latch-reset (runtime id)
  (%effect-latch-reset runtime id))

(defun effect-latch-destroy (runtime id)
  (%effect-latch-destroy runtime id))

;; 7. `PreparedAtomicRef`, `PreparedSynchronizedRef`, `PreparedSubscriptionRef`
(defun effect-atomic-ref-create (runtime initial)
  (with-bytes-foreign-slice (i-ptr i-len initial)
    (with-out-scalar (out-id :uint64)
      (%effect-atomic-ref-create runtime i-ptr i-len out-id))))

(defun effect-atomic-ref-get (runtime id &key (capacity 0) (as-string nil))
  (call-with-resizable-out-decoded capacity as-string
    (lambda (out-ptr out-cap out-len)
      (%effect-atomic-ref-get runtime id out-ptr out-cap out-len))))

(defun effect-atomic-ref-set (runtime id data)
  (with-bytes-foreign-slice (d-ptr d-len data)
    (%effect-atomic-ref-set runtime id d-ptr d-len)))

(defun effect-atomic-ref-swap (runtime id data &key capacity (as-string nil))
  "Atomically swap `PreparedAtomicRef` once (never double-mutates on retry).
When CAPACITY is NIL, probes current payload length non-destructively before swapping."
  (let ((cap (or capacity
                 (max 64
                      (if (stringp data) (length data) (if data (length data) 0))
                      (%probe-byte-length
                       (lambda (p c l) (%effect-atomic-ref-get runtime id p c l)))))))
    (if (zerop cap)
        (values +mandrill-status-invalid-arg+ nil)
        (with-bytes-foreign-slice (d-ptr d-len data)
          (%call-single-shot-out-decoded cap as-string
            (lambda (out-ptr out-cap out-len)
              (%effect-atomic-ref-swap runtime id d-ptr d-len out-ptr out-cap out-len)))))))

(defun effect-atomic-ref-destroy (runtime id)
  (%effect-atomic-ref-destroy runtime id))

(defun effect-sync-ref-create (runtime versions waiters initial)
  (with-bytes-foreign-slice (i-ptr i-len initial)
    (with-out-scalar (out-id :uint64)
      (%effect-sync-ref-create runtime versions waiters i-ptr i-len out-id))))

(defun effect-sync-ref-read (runtime id &key (capacity 0) (as-string nil))
  (call-with-resizable-out-decoded capacity as-string
    (lambda (out-ptr out-cap out-len)
      (%effect-sync-ref-read runtime id out-ptr out-cap out-len))))

(defun effect-sync-ref-update (runtime id data &key (timeout-ms 0) capacity (as-string nil))
  "Serialized update of `PreparedSynchronizedRef` once (never double-mutates on retry).
When CAPACITY is NIL, probes current payload length non-destructively before updating."
  (let ((cap (or capacity
                 (max 64
                      (if (stringp data) (length data) (if data (length data) 0))
                      (%probe-byte-length
                       (lambda (p c l) (%effect-sync-ref-read runtime id p c l)))))))
    (if (zerop cap)
        (values +mandrill-status-invalid-arg+ nil)
        (with-bytes-foreign-slice (d-ptr d-len data)
          (%call-single-shot-out-decoded cap as-string
            (lambda (out-ptr out-cap out-len)
              (%effect-sync-ref-update
               runtime id d-ptr d-len timeout-ms out-ptr out-cap out-len)))))))

(defun effect-sync-ref-destroy (runtime id)
  (%effect-sync-ref-destroy runtime id))

(defun effect-sub-ref-create (runtime capacity overflow-raw subscribers initial)
  (with-bytes-foreign-slice (i-ptr i-len initial)
    (with-out-scalar (out-id :uint64)
      (%effect-sub-ref-create runtime capacity overflow-raw subscribers i-ptr i-len out-id))))

(defun effect-sub-ref-read (runtime id &key (capacity 0) (as-string nil))
  (call-with-resizable-out-decoded capacity as-string
    (lambda (out-ptr out-cap out-len)
      (%effect-sub-ref-read runtime id out-ptr out-cap out-len))))

(defun effect-sub-ref-set (runtime id data &optional (timeout-ms 0))
  "Return `(values status delivered dropped)`."
  (with-bytes-foreign-slice (d-ptr d-len data)
    (cffi:with-foreign-objects ((out-del 'mandrill-usize) (out-drop 'mandrill-usize))
      (setf (cffi:mem-ref out-del 'mandrill-usize) 0
            (cffi:mem-ref out-drop 'mandrill-usize) 0)
      (let ((st (%effect-sub-ref-set runtime id d-ptr d-len timeout-ms out-del out-drop)))
        (if (= st +mandrill-status-ok+)
            (values st
                    (cffi:mem-ref out-del 'mandrill-usize)
                    (cffi:mem-ref out-drop 'mandrill-usize))
            (values st 0 0))))))

(defun effect-sub-ref-subscribe (runtime id &key (capacity 0) (as-string nil))
  "Return `(values status sub-id payload)`."
  (cffi:with-foreign-object (out-sub-id :uint64)
    (setf (cffi:mem-ref out-sub-id :uint64) 0)
    (multiple-value-bind (st payload)
        (call-with-resizable-out-decoded capacity as-string
          (lambda (out-ptr out-cap out-len)
            (%effect-sub-ref-subscribe runtime id out-ptr out-cap out-len out-sub-id)))
      (if (= st +mandrill-status-ok+)
          (values st (cffi:mem-ref out-sub-id :uint64) payload)
          (values st 0 nil)))))

(defun effect-sub-ref-destroy (runtime id)
  (%effect-sub-ref-destroy runtime id))

;; 8. Scoped `Pool` & `PreparedStream`
(defun effect-pool-create (runtime capacity idle-ttl-ms)
  (with-out-scalar (out-id :uint64)
    (%effect-pool-create runtime capacity idle-ttl-ms out-id)))

(defun effect-pool-acquire (runtime id)
  "Return `(values status lease-id token)`."
  (cffi:with-foreign-objects ((out-lease :uint64) (out-tok :uint64))
    (setf (cffi:mem-ref out-lease :uint64) 0
          (cffi:mem-ref out-tok :uint64) 0)
    (let ((st (%effect-pool-acquire runtime id out-lease out-tok)))
      (if (= st +mandrill-status-ok+)
          (values st
                  (cffi:mem-ref out-lease :uint64)
                  (cffi:mem-ref out-tok :uint64))
          (values st 0 0)))))

(defun effect-pool-lease-release (runtime lease-id)
  (%effect-pool-lease-release runtime lease-id))

(defun effect-pool-lease-discard (runtime lease-id)
  (%effect-pool-lease-discard runtime lease-id))

(defun effect-pool-shutdown (runtime id)
  (%effect-pool-shutdown runtime id))

(defun effect-pool-destroy (runtime id)
  (%effect-pool-destroy runtime id))

(defun effect-stream-rechunk-and-fold (runtime chunks batch-size &key (capacity 0) (as-string nil))
  (with-borrowed-slices (c-ptr c-count chunks)
    (call-with-resizable-out-decoded capacity as-string
      (lambda (out-ptr out-cap out-len)
        (%effect-stream-rechunk-and-fold
         runtime c-ptr c-count batch-size out-ptr out-cap out-len)))))

;; 9. `HttpTransport` Settlement / Loopback & Outbound `WebSocketTransport`
(defun effect-http-transport-pending-inspect (runtime op-id &optional (capacity 0))
  (call-with-resizable-out-bytes capacity
    (lambda (out-ptr out-cap out-len)
      (%effect-http-transport-pending-inspect runtime op-id out-ptr out-cap out-len))))

(defun effect-http-transport-settle-pending (runtime op-id status-code &key headers body)
  (with-header-pairs (h-ptr h-count headers)
    (with-bytes-foreign-slice (b-ptr b-len body)
      (%effect-http-transport-settle-pending
       runtime op-id status-code h-ptr h-count b-ptr b-len))))

(defun effect-http-transport-complete-loopback (runtime op-id)
  (%effect-http-transport-complete-loopback runtime op-id))

(defun effect-ws-client-connect (runtime op-id uri &key subprotocols
                                                        (max-message-bytes 65536)
                                                        (receive-buffer-bytes 4096)
                                                        (close-timeout-ms 5000))
  (with-utf8-foreign-slice (u-ptr u-len uri)
    (with-borrowed-slices (s-ptr s-count subprotocols)
      (with-out-scalar (out-conn-id :uint64)
        (%effect-ws-client-connect
         runtime op-id u-ptr u-len s-ptr s-count
         max-message-bytes receive-buffer-bytes close-timeout-ms out-conn-id)))))

(defun effect-ws-client-send (runtime conn-id kind data)
  (with-bytes-foreign-slice (d-ptr d-len data)
    (%effect-ws-client-send runtime conn-id kind d-ptr d-len)))

(defun effect-ws-client-recv (runtime conn-id &key (timeout-ms 0) (capacity 0))
  "Return `(values status kind-code close-code payload-octets)` (`kind`: `0=Text`, `1=Binary`, `2=Closed`)."
  (cffi:with-foreign-objects ((out-kind :uint32) (out-code :uint16))
    (setf (cffi:mem-ref out-kind :uint32) 0
          (cffi:mem-ref out-code :uint16) 0)
    (multiple-value-bind (st octets)
        (call-with-resizable-out-bytes capacity
          (lambda (out-ptr out-cap out-len)
            (%effect-ws-client-recv
             runtime conn-id timeout-ms out-kind out-code out-ptr out-cap out-len)))
      (if (= st +mandrill-status-ok+)
          (values st
                  (cffi:mem-ref out-kind :uint32)
                  (cffi:mem-ref out-code :uint16)
                  octets)
          (values st 0 0 nil)))))

(defun effect-ws-client-close (runtime conn-id code reason)
  (with-utf8-foreign-slice (r-ptr r-len reason)
    (%effect-ws-client-close runtime conn-id code r-ptr r-len)))

(defun effect-ws-client-subprotocol (runtime conn-id &optional (capacity 0))
  "Return `(values status subprotocol-or-nil)`."
  (cffi:with-foreign-object (out-has :uint32)
    (setf (cffi:mem-ref out-has :uint32) 0)
    (multiple-value-bind (st proto)
        (call-with-resizable-out-string capacity
          (lambda (out-ptr out-cap out-len)
            (%effect-ws-client-subprotocol runtime conn-id out-has out-ptr out-cap out-len)))
      (if (= st +mandrill-status-ok+)
          (values st (when (not (zerop (cffi:mem-ref out-has :uint32))) proto))
          (values st nil)))))

(defun effect-ws-client-peer-push (runtime conn-id kind is-end close-code data)
  (with-bytes-foreign-slice (d-ptr d-len data)
    (%effect-ws-client-peer-push runtime conn-id kind (if is-end 1 0) close-code d-ptr d-len)))

(defun effect-ws-client-release (runtime conn-id)
  (%effect-ws-client-release runtime conn-id))
