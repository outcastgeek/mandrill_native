;;;; CFFI bindings for `crates/effect_rayon` (`RayonCpu` regional parallel CPU pool).
;;;;
;;;; Rayon threads NEVER call back into SBCL; completed job results are pushed onto the
;;;; regional `EventRing` as `RayonCpuComplete(op-id)` and released via `event-release-payload`.

(in-package #:mandrill-ffi)

(def-rt-cfun "mandrill_rayon_submit_job" %rayon-submit-job
  ((runtime :pointer) (op-id :uint64) (job-kind :uint32)
   (input-ptr :pointer) (input-len mandrill-usize)))

(def-rt-cfun "mandrill_rayon_submit_hash_batch" %rayon-submit-hash-batch
  ((runtime :pointer) (op-id :uint64)
   (slices-ptr :pointer) (slice-count mandrill-usize)))

(def-rt-cfun "mandrill_rayon_read_result" %rayon-read-result
  ((runtime :pointer) (handle-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(defun rayon-submit-job (runtime op-id job-kind input)
  "Submit a parallel Rust CPU job (`+mandrill-rayon-*+`) on INPUT (string or octet vector)
onto `RayonCpu`. Completes on `EventRing` as `RayonCpuComplete(op-id)`."
  (with-bytes-foreign-slice (in-ptr in-len input)
    (%rayon-submit-job runtime op-id job-kind in-ptr in-len)))

(defun rayon-submit-hash-batch (runtime op-id slices)
  "Submit a parallel SHA-256 hash batch over SLICES (sequence of strings or octet vectors)
onto `RayonCpu`. Delivers contiguous `length(slices) * 32` digest bytes via `RayonCpuComplete(op-id)`."
  (with-borrowed-slices (s-ptr s-count slices)
    (%rayon-submit-hash-batch runtime op-id s-ptr s-count)))

(defun rayon-read-result (runtime handle-id capacity &key (as-string nil))
  "Copy a completed `RayonCpu` job output payload by HANDLE-ID into a buffer of CAPACITY bytes
(typically `runtime-event-payload-len`). Returns `(values status payload-or-nil)`."
  (declare (type (integer 0 *) capacity))
  (cffi:with-foreign-object (out-len 'mandrill-usize)
    (setf (cffi:mem-ref out-len 'mandrill-usize) 0)
    (with-foreign-out-buffer (out-ptr out-cap capacity)
      (let ((status (%rayon-read-result runtime handle-id out-ptr out-cap out-len)))
        (if (= status +mandrill-status-ok+)
            (let ((written (cffi:mem-ref out-len 'mandrill-usize)))
              (values status
                      (if as-string
                          (read-foreign-utf8-string out-ptr written)
                          (read-foreign-octets out-ptr written))))
            (values status nil))))))
