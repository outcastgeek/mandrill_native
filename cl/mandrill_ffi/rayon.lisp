;;;; CFFI bindings for `crates/effect_rayon` (`RayonCpu` regional parallel CPU pool).
;;;;
;;;; Rayon threads NEVER call back into SBCL; completed job results are pushed onto the
;;;; regional `EventRing` as `RayonCpuComplete(op-id)` and released via `event-release-payload`.

(in-package #:mandrill-ffi)

;; Raw C-ABI Entrypoints ------------------------------------------------------

(def-rt-cfun "mandrill_rayon_worker_count" %rayon-worker-count
  ((runtime :pointer) (out-workers :pointer)))

(def-rt-cfun "mandrill_rayon_active" %rayon-active
  ((runtime :pointer) (out-active :pointer)))

(def-rt-cfun "mandrill_rayon_submit_job" %rayon-submit-job
  ((runtime :pointer) (op-id :uint64) (job-kind :uint32)
   (input-ptr :pointer) (input-len mandrill-usize)))

(def-rt-cfun "mandrill_rayon_submit_zstd_compress_ex" %rayon-submit-zstd-compress-ex
  ((runtime :pointer) (op-id :uint64)
   (input-ptr :pointer) (input-len mandrill-usize)
   (level :int32)
   (dict-ptr :pointer) (dict-len mandrill-usize)))

(def-rt-cfun "mandrill_rayon_submit_zstd_decompress_ex" %rayon-submit-zstd-decompress-ex
  ((runtime :pointer) (op-id :uint64)
   (input-ptr :pointer) (input-len mandrill-usize)
   (max-output-bytes mandrill-usize)
   (dict-ptr :pointer) (dict-len mandrill-usize)))

(def-rt-cfun "mandrill_rayon_submit_hash_batch" %rayon-submit-hash-batch
  ((runtime :pointer) (op-id :uint64)
   (slices-ptr :pointer) (slice-count mandrill-usize)))

(def-rt-cfun "mandrill_rayon_submit_compress_batch" %rayon-submit-compress-batch
  ((runtime :pointer) (op-id :uint64)
   (slices-ptr :pointer) (slice-count mandrill-usize)
   (level :int32)))

(def-rt-cfun "mandrill_rayon_prepared_run" %rayon-prepared-run
  ((runtime :pointer) (input :uint64) (out-result :pointer)))

(def-rt-cfun "mandrill_rayon_read_result" %rayon-read-result
  ((runtime :pointer) (handle-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; Public High-Level Wrappers -------------------------------------------------

(defun rayon-worker-count (runtime)
  "Query configured `RayonCpu` worker thread count (`0` when disabled)."
  (with-out-scalar (out-workers 'mandrill-usize)
    (%rayon-worker-count runtime out-workers)))

(defun rayon-active (runtime)
  "Query currently active jobs admitted to `RayonCpu`."
  (with-out-scalar (out-active 'mandrill-usize)
    (%rayon-active runtime out-active)))

(defun rayon-submit-job (runtime op-id job-kind input)
  "Submit a parallel Rust CPU job (`+mandrill-rayon-*+`) on INPUT (string or octet vector)
onto `RayonCpu`. Completes on `EventRing` as `RayonCpuComplete(op-id)`."
  (with-bytes-foreign-slice (in-ptr in-len input)
    (%rayon-submit-job runtime op-id job-kind in-ptr in-len)))

(defun rayon-submit-zstd-compress-ex (runtime op-id input level &optional dict)
  "Submit a Zstd compression job with explicit LEVEL (`-7..=22`) and optional DICT."
  (with-foreign-slices ((in-ptr in-len input :bytes)
                        (d-ptr d-len dict :bytes))
    (%rayon-submit-zstd-compress-ex runtime op-id in-ptr in-len level d-ptr d-len)))

(defun rayon-submit-zstd-decompress-ex (runtime op-id input max-output-bytes &optional dict)
  "Submit a bounded Zstd decompression job with strict MAX-OUTPUT-BYTES and optional DICT."
  (with-foreign-slices ((in-ptr in-len input :bytes)
                        (d-ptr d-len dict :bytes))
    (%rayon-submit-zstd-decompress-ex runtime op-id in-ptr in-len max-output-bytes d-ptr d-len)))

(defun rayon-submit-hash-batch (runtime op-id slices)
  "Submit a parallel SHA-256 hash batch over SLICES (sequence of strings or octet vectors)
onto `RayonCpu`. Delivers contiguous `length(slices) * 32` digest bytes via `RayonCpuComplete(op-id)`."
  (with-borrowed-slices (s-ptr s-count slices)
    (%rayon-submit-hash-batch runtime op-id s-ptr s-count)))

(defun rayon-submit-compress-batch (runtime op-id slices level)
  "Submit a parallel Zstd compression batch over SLICES at compression LEVEL (`-7..=22`)."
  (with-borrowed-slices (s-ptr s-count slices)
    (%rayon-submit-compress-batch runtime op-id s-ptr s-count level)))

(defun rayon-prepared-run (runtime input)
  "Execute one fixed-worker regional CPU job through `effect_rayon::RayonCpu::prepare`."
  (with-out-scalar (out-val :uint64)
    (%rayon-prepared-run runtime input out-val)))

(defun rayon-read-result (runtime handle-id capacity &key (as-string nil))
  "Copy a completed `RayonCpu` job output payload by HANDLE-ID via lossless two-phase sizing
(starting at CAPACITY and retrying once with exact `*out_len` on `MemoryUnderbudget`).
Returns `(values status payload-or-nil)`."
  (declare (type (integer 0 *) capacity))
  (call-with-resizable-out-decoded capacity as-string
    (lambda (out-ptr out-cap out-len)
      (%rayon-read-result runtime handle-id out-ptr out-cap out-len))))
