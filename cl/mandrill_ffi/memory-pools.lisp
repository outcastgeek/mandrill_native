;;;; CFFI bindings for Phase R9 memory telemetry, `effect::Diagnostics`,
;;;; `effect::PreparedConsole`, managed regional `MemoryScope`s (`BoundedAllocation` /
;;;; `PreparedReuse`), `Buffer` / `SharedBuffer` / `Text`, `SlotPool<Buffer>`,
;;;; `FramePool`, and `NativeAllocationDomain` (`crates/mandrill_runtime/src/c_api_memory.rs`).

(in-package #:mandrill-ffi)

;; Pure-Lisp Telemetry Value Structs -----------------------------------------

(defstruct region-usage
  (reserved 0 :type (unsigned-byte 64))
  (committed 0 :type (unsigned-byte 64))
  (retained-backing 0 :type (unsigned-byte 64))
  (high-water-retained 0 :type (unsigned-byte 64))
  (active-payload 0 :type (unsigned-byte 64))
  (active-backing 0 :type (unsigned-byte 64))
  (high-water-backing 0 :type (unsigned-byte 64))
  (active-allocations 0 :type (unsigned-byte 64))
  (rejected-allocations 0 :type (unsigned-byte 64)))

(defstruct memory-report-full
  (reserved 0 :type (unsigned-byte 64))
  (committed 0 :type (unsigned-byte 64))
  (backing 0 :type (unsigned-byte 64))
  (control 0 :type (unsigned-byte 64))
  (partition-storage 0 :type (unsigned-byte 64))
  (padding 0 :type (unsigned-byte 64))
  (unassigned 0 :type (unsigned-byte 64))
  (alignment 0 :type (unsigned-byte 64)))

(defstruct slot-pool-usage
  (capacity 0 :type (unsigned-byte 64))
  (active 0 :type (unsigned-byte 64))
  (high-water-active 0 :type (unsigned-byte 64))
  (retired 0 :type (unsigned-byte 64))
  (closed 0 :type (unsigned-byte 64))
  (attempts 0 :type (unsigned-byte 64))
  (refusals 0 :type (unsigned-byte 64)))

(defstruct run-frames-usage
  (work (make-slot-pool-usage) :type slot-pool-usage)
  (cleanup (make-slot-pool-usage) :type slot-pool-usage)
  (cancellations (make-slot-pool-usage) :type slot-pool-usage)
  (child-cancellations (make-slot-pool-usage) :type slot-pool-usage)
  (has-cancellations 0 :type (unsigned-byte 32))
  (has-child-cancellations 0 :type (unsigned-byte 32)))

(defstruct program-allocator-usage
  (allocation-calls 0 :type (unsigned-byte 64))
  (refused-calls 0 :type (unsigned-byte 64))
  (deallocation-calls 0 :type (unsigned-byte 64))
  (live-payload 0 :type (unsigned-byte 64))
  (high-water-payload 0 :type (unsigned-byte 64))
  (bootstrap-reserved 0 :type (unsigned-byte 64))
  (process-reserved 0 :type (unsigned-byte 64))
  (bootstrap-allocation-calls 0 :type (unsigned-byte 64))
  (bootstrap-refused-calls 0 :type (unsigned-byte 64))
  (bootstrap-live-payload 0 :type (unsigned-byte 64))
  (process-allocation-calls 0 :type (unsigned-byte 64))
  (process-refused-calls 0 :type (unsigned-byte 64))
  (process-live-payload 0 :type (unsigned-byte 64)))

;; Struct Readers ------------------------------------------------------------

(defun %read-foreign-region-usage (ptr)
  (cffi:with-foreign-slots ((reserved committed retained-backing high-water-retained
                             active-payload active-backing high-water-backing
                             active-allocations rejected-allocations)
                            ptr (:struct mandrill-region-usage))
    (make-region-usage
     :reserved reserved :committed committed
     :retained-backing retained-backing :high-water-retained high-water-retained
     :active-payload active-payload :active-backing active-backing
     :high-water-backing high-water-backing
     :active-allocations active-allocations :rejected-allocations rejected-allocations)))

(defun %read-foreign-memory-report-full (ptr)
  (cffi:with-foreign-slots ((reserved committed backing control
                             partition-storage padding unassigned alignment)
                            ptr (:struct mandrill-memory-report-full))
    (make-memory-report-full
     :reserved reserved :committed committed :backing backing :control control
     :partition-storage partition-storage :padding padding
     :unassigned unassigned :alignment alignment)))

(defun %read-foreign-slot-pool-usage (ptr)
  (cffi:with-foreign-slots ((capacity active high-water-active retired closed attempts refusals)
                            ptr (:struct mandrill-slot-pool-usage))
    (make-slot-pool-usage
     :capacity capacity :active active :high-water-active high-water-active
     :retired retired :closed closed :attempts attempts :refusals refusals)))

(defun %read-foreign-run-frames-usage (ptr)
  (cffi:with-foreign-slots ((has-cancellations has-child-cancellations)
                            ptr (:struct mandrill-run-frames-usage))
    (make-run-frames-usage
     :work (%read-foreign-slot-pool-usage
            (cffi:foreign-slot-pointer ptr '(:struct mandrill-run-frames-usage) 'work))
     :cleanup (%read-foreign-slot-pool-usage
               (cffi:foreign-slot-pointer ptr '(:struct mandrill-run-frames-usage) 'cleanup))
     :cancellations (%read-foreign-slot-pool-usage
                     (cffi:foreign-slot-pointer ptr '(:struct mandrill-run-frames-usage) 'cancellations))
     :child-cancellations (%read-foreign-slot-pool-usage
                           (cffi:foreign-slot-pointer ptr '(:struct mandrill-run-frames-usage) 'child-cancellations))
     :has-cancellations has-cancellations
     :has-child-cancellations has-child-cancellations)))

(defun %read-foreign-program-allocator-usage (ptr)
  (cffi:with-foreign-slots ((allocation-calls refused-calls deallocation-calls
                             live-payload high-water-payload
                             bootstrap-reserved process-reserved
                             bootstrap-allocation-calls bootstrap-refused-calls
                             bootstrap-live-payload
                             process-allocation-calls process-refused-calls
                             process-live-payload)
                            ptr (:struct mandrill-program-allocator-usage))
    (make-program-allocator-usage
     :allocation-calls allocation-calls :refused-calls refused-calls
     :deallocation-calls deallocation-calls :live-payload live-payload
     :high-water-payload high-water-payload :bootstrap-reserved bootstrap-reserved
     :process-reserved process-reserved
     :bootstrap-allocation-calls bootstrap-allocation-calls
     :bootstrap-refused-calls bootstrap-refused-calls
     :bootstrap-live-payload bootstrap-live-payload
     :process-allocation-calls process-allocation-calls
     :process-refused-calls process-refused-calls
     :process-live-payload process-live-payload)))

;; Raw C-ABI Entrypoints (44 functions matching `c_api_memory.rs`) -----------

;; 1. Runtime Memory & Allocator Telemetry
(def-rt-cfun "mandrill_runtime_region_usage" %runtime-region-usage
  ((runtime :pointer) (region-idx :uint32) (out-usage :pointer)))

(def-rt-cfun "mandrill_runtime_memory_report_full" %runtime-memory-report-full
  ((runtime :pointer) (out-report :pointer)))

(def-rt-cfun "mandrill_runtime_run_frames_usage" %runtime-run-frames-usage
  ((runtime :pointer) (out-usage :pointer)))

(def-rt-cfun "mandrill_runtime_program_allocator_usage" %runtime-program-allocator-usage
  ((runtime :pointer) (out-usage :pointer)))

;; 2. `effect::Diagnostics` & `effect::PreparedConsole`
(def-rt-cfun "mandrill_effect_diagnostics_record" %effect-diagnostics-record
  ((runtime :pointer) (msg-ptr :pointer) (msg-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_diagnostics_drain" %effect-diagnostics-drain
  ((runtime :pointer) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_diagnostics_discarded" %effect-diagnostics-discarded
  ((runtime :pointer) (out-discarded :pointer)))

(def-rt-cfun "mandrill_effect_console_write" %effect-console-write
  ((runtime :pointer) (channel :uint32) (msg-ptr :pointer) (msg-len mandrill-usize)))

;; 3. Managed Regional `MemoryScope`
(def-rt-cfun "mandrill_memory_scope_create" %memory-scope-create
  ((runtime :pointer) (bytes :uint64) (memory-policy :uint32) (alignment :uint64) (out-scope-id :pointer)))

(def-rt-cfun "mandrill_memory_scope_seal" %memory-scope-seal
  ((runtime :pointer) (scope-id :uint64)))

(def-rt-cfun "mandrill_memory_scope_report" %memory-scope-report
  ((runtime :pointer) (scope-id :uint64) (out-report :pointer)))

(def-rt-cfun "mandrill_memory_scope_usage" %memory-scope-usage
  ((runtime :pointer) (scope-id :uint64) (region-idx :uint32) (out-usage :pointer)))

(def-rt-cfun "mandrill_memory_scope_close" %memory-scope-close
  ((runtime :pointer) (scope-id :uint64)))

(def-rt-cfun "mandrill_memory_scope_destroy" %memory-scope-destroy
  ((runtime :pointer) (scope-id :uint64)))

;; 4. Regional `Buffer` / `SharedBuffer` / `Text`
(def-rt-cfun "mandrill_memory_buffer_alloc" %memory-buffer-alloc
  ((runtime :pointer) (scope-id :uint64) (capacity mandrill-usize) (out-buf-id :pointer)))

(def-rt-cfun "mandrill_memory_buffer_write" %memory-buffer-write
  ((runtime :pointer) (buf-id :uint64) (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_memory_buffer_read" %memory-buffer-read
  ((runtime :pointer) (buf-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_memory_buffer_share" %memory-buffer-share
  ((runtime :pointer) (buf-id :uint64) (out-shared-id :pointer)))

(def-rt-cfun "mandrill_memory_buffer_share_clone" %memory-buffer-share-clone
  ((runtime :pointer) (shared-id :uint64) (out-clone-id :pointer)))

(def-rt-cfun "mandrill_memory_buffer_release" %memory-buffer-release
  ((runtime :pointer) (buf-id :uint64)))

(def-rt-cfun "mandrill_memory_text_alloc" %memory-text-alloc
  ((runtime :pointer) (scope-id :uint64) (capacity mandrill-usize) (out-text-id :pointer)))

(def-rt-cfun "mandrill_memory_text_push" %memory-text-push
  ((runtime :pointer) (text-id :uint64) (str-ptr :pointer) (str-len mandrill-usize)))

(def-rt-cfun "mandrill_memory_text_read" %memory-text-read
  ((runtime :pointer) (text-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_memory_text_release" %memory-text-release
  ((runtime :pointer) (text-id :uint64)))

;; 5. Regional `SlotPool<Buffer>`
(def-rt-cfun "mandrill_memory_slot_pool_create" %memory-slot-pool-create
  ((runtime :pointer) (scope-id :uint64)
   (count mandrill-usize) (buf-bytes mandrill-usize) (out-pool-id :pointer)))

(def-rt-cfun "mandrill_memory_slot_pool_checkout" %memory-slot-pool-checkout
  ((runtime :pointer) (pool-id :uint64) (out-buf-id :pointer)))

(def-rt-cfun "mandrill_memory_slot_pool_usage" %memory-slot-pool-usage
  ((runtime :pointer) (pool-id :uint64) (out-usage :pointer)))

(def-rt-cfun "mandrill_memory_slot_pool_close" %memory-slot-pool-close
  ((runtime :pointer) (pool-id :uint64)))

(def-rt-cfun "mandrill_memory_slot_pool_destroy" %memory-slot-pool-destroy
  ((runtime :pointer) (pool-id :uint64)))

;; 6. Regional `FramePool`
(def-rt-cfun "mandrill_memory_frame_pool_create" %memory-frame-pool-create
  ((runtime :pointer) (scope-id :uint64)
   (count mandrill-usize) (frame-bytes mandrill-usize) (frame-align mandrill-usize)
   (out-pool-id :pointer)))

(def-rt-cfun "mandrill_memory_frame_pool_reserve" %memory-frame-pool-reserve
  ((runtime :pointer) (pool-id :uint64) (out-frame-id :pointer)))

(def-rt-cfun "mandrill_memory_frame_write" %memory-frame-write
  ((runtime :pointer) (frame-id :uint64) (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_memory_frame_read" %memory-frame-read
  ((runtime :pointer) (frame-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_memory_frame_release" %memory-frame-release
  ((runtime :pointer) (frame-id :uint64)))

(def-rt-cfun "mandrill_memory_frame_pool_usage" %memory-frame-pool-usage
  ((runtime :pointer) (pool-id :uint64) (out-usage :pointer)))

(def-rt-cfun "mandrill_memory_frame_pool_close" %memory-frame-pool-close
  ((runtime :pointer) (pool-id :uint64)))

(def-rt-cfun "mandrill_memory_frame_pool_destroy" %memory-frame-pool-destroy
  ((runtime :pointer) (pool-id :uint64)))

;; 7. Regional `NativeAllocationDomain`
(def-rt-cfun "mandrill_memory_native_domain_create" %memory-native-domain-create
  ((runtime :pointer) (scope-id :uint64)
   (class-bytes mandrill-usize) (class-align mandrill-usize) (slots mandrill-usize)
   (out-domain-id :pointer)))

(def-rt-cfun "mandrill_memory_native_domain_alloc" %memory-native-domain-alloc
  ((runtime :pointer) (domain-id :uint64)
   (bytes mandrill-usize) (align mandrill-usize) (out-alloc-id :pointer)))

(def-rt-cfun "mandrill_memory_native_alloc_write" %memory-native-alloc-write
  ((runtime :pointer) (alloc-id :uint64) (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_memory_native_alloc_read" %memory-native-alloc-read
  ((runtime :pointer) (alloc-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_memory_native_alloc_release" %memory-native-alloc-release
  ((runtime :pointer) (alloc-id :uint64)))

(def-rt-cfun "mandrill_memory_native_domain_close" %memory-native-domain-close
  ((runtime :pointer) (domain-id :uint64)))

(def-rt-cfun "mandrill_memory_native_domain_destroy" %memory-native-domain-destroy
  ((runtime :pointer) (domain-id :uint64)))

;; Public High-Level Wrappers ------------------------------------------------

;; 1. Runtime Memory & Allocator Telemetry
(defun runtime-region-usage (runtime region-idx)
  (cffi:with-foreign-object (out-ptr '(:struct mandrill-region-usage))
    (let ((st (%runtime-region-usage runtime region-idx out-ptr)))
      (if (= st +mandrill-status-ok+)
          (values st (%read-foreign-region-usage out-ptr))
          (values st nil)))))

(defun runtime-memory-report-full (runtime)
  (cffi:with-foreign-object (out-ptr '(:struct mandrill-memory-report-full))
    (let ((st (%runtime-memory-report-full runtime out-ptr)))
      (if (= st +mandrill-status-ok+)
          (values st (%read-foreign-memory-report-full out-ptr))
          (values st nil)))))

(defun runtime-run-frames-usage (runtime)
  (cffi:with-foreign-object (out-ptr '(:struct mandrill-run-frames-usage))
    (let ((st (%runtime-run-frames-usage runtime out-ptr)))
      (if (= st +mandrill-status-ok+)
          (values st (%read-foreign-run-frames-usage out-ptr))
          (values st nil)))))

(defun runtime-program-allocator-usage (runtime)
  (cffi:with-foreign-object (out-ptr '(:struct mandrill-program-allocator-usage))
    (let ((st (%runtime-program-allocator-usage runtime out-ptr)))
      (if (= st +mandrill-status-ok+)
          (values st (%read-foreign-program-allocator-usage out-ptr))
          (values st nil)))))

;; 2. `effect::Diagnostics` & `effect::PreparedConsole`
(defun effect-diagnostics-record (runtime message)
  (with-utf8-foreign-slice (m-ptr m-len message)
    (%effect-diagnostics-record runtime m-ptr m-len)))

(defun effect-diagnostics-drain (runtime &optional (capacity 0))
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%effect-diagnostics-drain runtime out-ptr out-cap out-len))))

(defun effect-diagnostics-discarded (runtime)
  (with-out-scalar (out-val :uint64)
    (%effect-diagnostics-discarded runtime out-val)))

(defun effect-console-write (runtime channel message)
  (with-utf8-foreign-slice (m-ptr m-len message)
    (%effect-console-write runtime channel m-ptr m-len)))

;; 3. Managed Regional `MemoryScope`
(defun memory-scope-create (runtime bytes &key (memory-policy +mandrill-memory-policy-bounded-allocation+)
                                               (alignment 0))
  (with-out-scalar (out-id :uint64)
    (%memory-scope-create runtime bytes memory-policy alignment out-id)))

(defun memory-scope-seal (runtime scope-id)
  (%memory-scope-seal runtime scope-id))

(defun memory-scope-report (runtime scope-id)
  (cffi:with-foreign-object (out-ptr '(:struct mandrill-memory-report-full))
    (let ((st (%memory-scope-report runtime scope-id out-ptr)))
      (if (= st +mandrill-status-ok+)
          (values st (%read-foreign-memory-report-full out-ptr))
          (values st nil)))))

(defun memory-scope-usage (runtime scope-id &optional (region-idx 0))
  (cffi:with-foreign-object (out-ptr '(:struct mandrill-region-usage))
    (let ((st (%memory-scope-usage runtime scope-id region-idx out-ptr)))
      (if (= st +mandrill-status-ok+)
          (values st (%read-foreign-region-usage out-ptr))
          (values st nil)))))

(defun memory-scope-close (runtime scope-id)
  (%memory-scope-close runtime scope-id))

(defun memory-scope-destroy (runtime scope-id)
  (%memory-scope-destroy runtime scope-id))

;; 4. Regional `Buffer` / `SharedBuffer` / `Text`
(defun memory-buffer-alloc (runtime scope-id capacity)
  (with-out-scalar (out-id :uint64)
    (%memory-buffer-alloc runtime scope-id capacity out-id)))

(defun memory-buffer-write (runtime buf-id data)
  (with-bytes-foreign-slice (d-ptr d-len data)
    (%memory-buffer-write runtime buf-id d-ptr d-len)))

(defun memory-buffer-read (runtime buf-id &key (capacity 0) (as-string nil))
  (call-with-resizable-out-decoded capacity as-string
    (lambda (out-ptr out-cap out-len)
      (%memory-buffer-read runtime buf-id out-ptr out-cap out-len))))

(defun memory-buffer-share (runtime buf-id)
  (with-out-scalar (out-id :uint64)
    (%memory-buffer-share runtime buf-id out-id)))

(defun memory-buffer-share-clone (runtime shared-id)
  (with-out-scalar (out-id :uint64)
    (%memory-buffer-share-clone runtime shared-id out-id)))

(defun memory-buffer-release (runtime buf-id)
  (%memory-buffer-release runtime buf-id))

(defun memory-text-alloc (runtime scope-id capacity)
  (with-out-scalar (out-id :uint64)
    (%memory-text-alloc runtime scope-id capacity out-id)))

(defun memory-text-push (runtime text-id text)
  (with-utf8-foreign-slice (s-ptr s-len text)
    (%memory-text-push runtime text-id s-ptr s-len)))

(defun memory-text-read (runtime text-id &optional (capacity 0))
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%memory-text-read runtime text-id out-ptr out-cap out-len))))

(defun memory-text-release (runtime text-id)
  (%memory-text-release runtime text-id))

;; 5. Regional `SlotPool<Buffer>`
(defun memory-slot-pool-create (runtime scope-id count buf-bytes)
  (with-out-scalar (out-id :uint64)
    (%memory-slot-pool-create runtime scope-id count buf-bytes out-id)))

(defun memory-slot-pool-checkout (runtime pool-id)
  (with-out-scalar (out-id :uint64)
    (%memory-slot-pool-checkout runtime pool-id out-id)))

(defun memory-slot-pool-usage (runtime pool-id)
  (cffi:with-foreign-object (out-ptr '(:struct mandrill-slot-pool-usage))
    (let ((st (%memory-slot-pool-usage runtime pool-id out-ptr)))
      (if (= st +mandrill-status-ok+)
          (values st (%read-foreign-slot-pool-usage out-ptr))
          (values st nil)))))

(defun memory-slot-pool-close (runtime pool-id)
  (%memory-slot-pool-close runtime pool-id))

(defun memory-slot-pool-destroy (runtime pool-id)
  (%memory-slot-pool-destroy runtime pool-id))

;; 6. Regional `FramePool`
(defun memory-frame-pool-create (runtime scope-id count frame-bytes &optional (frame-align 0))
  (with-out-scalar (out-id :uint64)
    (%memory-frame-pool-create runtime scope-id count frame-bytes frame-align out-id)))

(defun memory-frame-pool-reserve (runtime pool-id)
  (with-out-scalar (out-id :uint64)
    (%memory-frame-pool-reserve runtime pool-id out-id)))

(defun memory-frame-write (runtime frame-id data)
  (with-bytes-foreign-slice (d-ptr d-len data)
    (%memory-frame-write runtime frame-id d-ptr d-len)))

(defun memory-frame-read (runtime frame-id &key (capacity 0) (as-string nil))
  (call-with-resizable-out-decoded capacity as-string
    (lambda (out-ptr out-cap out-len)
      (%memory-frame-read runtime frame-id out-ptr out-cap out-len))))

(defun memory-frame-release (runtime frame-id)
  (%memory-frame-release runtime frame-id))

(defun memory-frame-pool-usage (runtime pool-id)
  (cffi:with-foreign-object (out-ptr '(:struct mandrill-slot-pool-usage))
    (let ((st (%memory-frame-pool-usage runtime pool-id out-ptr)))
      (if (= st +mandrill-status-ok+)
          (values st (%read-foreign-slot-pool-usage out-ptr))
          (values st nil)))))

(defun memory-frame-pool-close (runtime pool-id)
  (%memory-frame-pool-close runtime pool-id))

(defun memory-frame-pool-destroy (runtime pool-id)
  (%memory-frame-pool-destroy runtime pool-id))

;; 7. Regional `NativeAllocationDomain`
(defun memory-native-domain-create (runtime scope-id class-bytes class-align slots)
  (with-out-scalar (out-id :uint64)
    (%memory-native-domain-create runtime scope-id class-bytes class-align slots out-id)))

(defun memory-native-domain-alloc (runtime domain-id bytes &optional (align 0))
  (with-out-scalar (out-id :uint64)
    (%memory-native-domain-alloc runtime domain-id bytes align out-id)))

(defun memory-native-alloc-write (runtime alloc-id data)
  (with-bytes-foreign-slice (d-ptr d-len data)
    (%memory-native-alloc-write runtime alloc-id d-ptr d-len)))

(defun memory-native-alloc-read (runtime alloc-id &key (capacity 0) (as-string nil))
  (call-with-resizable-out-decoded capacity as-string
    (lambda (out-ptr out-cap out-len)
      (%memory-native-alloc-read runtime alloc-id out-ptr out-cap out-len))))

(defun memory-native-alloc-release (runtime alloc-id)
  (%memory-native-alloc-release runtime alloc-id))

(defun memory-native-domain-close (runtime domain-id)
  (%memory-native-domain-close runtime domain-id))

(defun memory-native-domain-destroy (runtime domain-id)
  (%memory-native-domain-destroy runtime domain-id))
