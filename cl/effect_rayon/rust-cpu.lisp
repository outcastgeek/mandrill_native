;;;; cl/effect_rayon/rust-cpu.lisp
;;;;
;;;; Async-submit parallel Rust `RayonCpu` jobs via `mandrill-ffi:rayon-*` + `EventRing`,
;;;; releasing pinned payload handles uninterruptibly on every `Exit`.

(in-package #:effect-rayon)

(eff:def-env RayonRuntimeEnv ()
  :ctor make-rayon-runtime-env
  :capabilities (:runtime :cpu :cancellation))

;; Rust `MandrillRayonJobKind` enum, pool queries, & result readback -----------

(eff:def-enum RayonJobKind (:prefix rayon-job-kind :code-type :u32)
  (RayonSha256            :code ffi:+mandrill-rayon-sha256+)
  (RayonZstdCompress      :code ffi:+mandrill-rayon-zstd-compress+)
  (RayonZstdDecompress    :code ffi:+mandrill-rayon-zstd-decompress+)
  (RayonParallelHashBatch :code ffi:+mandrill-rayon-parallel-hash-batch+))

(eff:def-ffi-effect rayon-worker-count (-> :ufix)
  :cap eff:HasCpu :handle eff:cpu-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "rayon-worker-count"
  :lisp (ffi:rayon-worker-count rt-raw))

(eff:def-ffi-effect rayon-active (-> :ufix)
  :cap eff:HasCpu :handle eff:cpu-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "rayon-active"
  :lisp (ffi:rayon-active rt-raw))

(eff:def-ffi-effect rayon-prepared-run ((input :u64) -> :u64)
  :cap eff:HasCpu :handle eff:cpu-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "rayon-prepared-run"
  :lisp (ffi:rayon-prepared-run rt-raw input))

(eff:def-ffi-effect rayon-read-result ((handle-id :u64) (capacity :ufix) -> eff:Octets)
  :cap eff:HasCpu :handle eff:cpu-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "rayon-read-result"
  :lisp (ffi:rayon-read-result rt-raw handle-id capacity :as-string cl:nil))

(eff:def-const +min-zstd-level+ :i32 -7 "Minimum valid Zstd compression level.")
(eff:def-const +max-zstd-level+ :i32 22 "Maximum valid Zstd compression level.")

(coalton-toplevel

  ;; Rust `RayonCpu` async job submission --------------------------------------

  (declare %rayon-await-octets (eff:HasCpu :r => String * (:r * U64 -> I32) -> (eff:Effect :r eff:RuntimeError eff:Octets)))
  (define (%rayon-await-octets ctx submit-fn)
    (do
      (rt-handle <- (eff:eff-asks eff:cpu-handle))
      (eff:eff-bracket
       (eff:eff-interruptible (eff:await-runtime-op submit-fn))
       (fn (ev _) (eff:async-event-release-payload rt-handle ev))
       (fn (ev)
         (let ((st (eff:async-event-status ev)))
           (if (== st 0)
               (eff:eff-succeed (eff:async-event-read-octets ev))
               (eff:eff-fail
                (eff:runtime-error-from-status
                 st (eff:runtime-last-error-detail
                     (eff:runtime-handle-raw rt-handle) st ctx)))))))))

  (declare %opt-dict->octets ((Optional eff:Octets) -> eff:Octets))
  (define (%opt-dict->octets opt-dict)
    (match opt-dict
      ((Some d) d)
      ((None)   (eff:octets-empty))))

  (declare rayon-submit-raw (eff:HasCpu :r => RayonJobKind * eff:Octets -> (eff:Effect :r eff:RuntimeError eff:Octets)))
  (define (rayon-submit-raw kind input)
    (match kind
      ((RayonParallelHashBatch)
       (eff:eff-fail
        (eff:RtInvalidArg "rayon-submit-raw: RayonParallelHashBatch requires rayon-parallel-hash-batch")))
      (_
       (let ((kind-code (rayon-job-kind-code kind)))
         (%rayon-await-octets
          "rayon-submit-job"
          (fn (e op-id)
            (let ((rt (eff:runtime-handle-raw (eff:cpu-handle e))))
              (lisp (-> I32) (rt op-id kind-code input)
                (ffi:rayon-submit-job rt op-id kind-code input)))))))))

  (declare rayon-sha256 (eff:HasCpu :r => eff:Octets -> (eff:Effect :r eff:RuntimeError eff:Octets)))
  (define (rayon-sha256 input) (rayon-submit-raw RayonSha256 input))

  (declare rayon-zstd-compress (eff:HasCpu :r => eff:Octets -> (eff:Effect :r eff:RuntimeError eff:Octets)))
  (define (rayon-zstd-compress input) (rayon-submit-raw RayonZstdCompress input))

  (declare rayon-sha256-string (eff:HasCpu :r => String -> (eff:Effect :r eff:RuntimeError String)))
  (define (rayon-sha256-string text)
    (eff:eff-map eff:octets->hex (rayon-sha256 (eff:octets-from-string text))))

  (declare rayon-zstd-decompress (eff:HasCpu :r => eff:Octets -> (eff:Effect :r eff:RuntimeError eff:Octets)))
  (define (rayon-zstd-decompress compressed)
    (do
      (eff:require (> (eff:octets-length compressed) 0)
                   (eff:RtProtocolError "rayon-zstd-decompress: compressed frame must not be empty"))
      (rayon-submit-raw RayonZstdDecompress compressed)))

  (declare rayon-zstd-compress-ex
           (eff:HasCpu :r => eff:Octets * I32 * (Optional eff:Octets)
            -> (eff:Effect :r eff:RuntimeError eff:Octets)))
  (define (rayon-zstd-compress-ex input level dict)
    "Compress `input` via `RayonCpu` with explicit Zstd `level` (`-7..=22`) and optional `dict`."
    (do
      (eff:require (and (>= level +min-zstd-level+) (<= level +max-zstd-level+))
                   (eff:RtInvalidArg "rayon-zstd-compress-ex: level must be in -7..=22"))
      (let dict-bytes = (%opt-dict->octets dict))
      (%rayon-await-octets
       "rayon-zstd-compress-ex"
       (fn (e op-id)
         (let ((rt (eff:runtime-handle-raw (eff:cpu-handle e))))
           (lisp (-> I32) (rt op-id input level dict-bytes)
             (ffi:rayon-submit-zstd-compress-ex rt op-id input level dict-bytes)))))))

  (declare rayon-zstd-decompress-ex
           (eff:HasCpu :r => eff:Octets * UFix * (Optional eff:Octets)
            -> (eff:Effect :r eff:RuntimeError eff:Octets)))
  (define (rayon-zstd-decompress-ex compressed max-output-bytes dict)
    "Decompress `compressed` via `RayonCpu` enforcing strict `max-output-bytes` cap and optional `dict`."
    (do
      (eff:require (> max-output-bytes 0)
                   (eff:RtInvalidArg "rayon-zstd-decompress-ex: max-output-bytes must be > 0"))
      (eff:require (> (eff:octets-length compressed) 0)
                   (eff:RtProtocolError "rayon-zstd-decompress-ex: compressed frame must not be empty"))
      (let dict-bytes = (%opt-dict->octets dict))
      (%rayon-await-octets
       "rayon-zstd-decompress-ex"
       (fn (e op-id)
         (let ((rt (eff:runtime-handle-raw (eff:cpu-handle e))))
           (lisp (-> I32) (rt op-id compressed max-output-bytes dict-bytes)
             (ffi:rayon-submit-zstd-decompress-ex rt op-id compressed max-output-bytes dict-bytes)))))))

  (declare rayon-parallel-hash-batch (eff:HasCpu :r => (List eff:Octets) -> (eff:Effect :r eff:RuntimeError (List eff:Octets))))
  (define (rayon-parallel-hash-batch inputs)
    (match inputs
      ((Nil) (eff:eff-succeed Nil))
      (_
       (let ((item-count (eff:list-count inputs))
             (ok-list    (the ((List eff:Octets) -> (Result eff:RuntimeError (List eff:Octets))) Ok))
             (err-proto  (the (String -> (Result eff:RuntimeError (List eff:Octets))) (fn (m) (Err (eff:RtProtocolError m))))))
         (do
           (flat <- (%rayon-await-octets
                     "rayon-submit-hash-batch"
                     (fn (e op-id)
                       (let ((rt (eff:runtime-handle-raw (eff:cpu-handle e))))
                         (lisp (-> I32) (rt op-id inputs)
                           (ffi:rayon-submit-hash-batch rt op-id inputs))))))
           (eff:eff-try-sync
            (fn () (lisp (-> (Result eff:RuntimeError (List eff:Octets)))
                         (flat item-count ok-list err-proto)
                     (pool:unpack-hash-batch-digests flat item-count ok-list err-proto)))))))))

  (declare rayon-parallel-hash-strings (eff:HasCpu :r => (List String) -> (eff:Effect :r eff:RuntimeError (List String))))
  (define (rayon-parallel-hash-strings texts)
    (eff:eff-map (fn (digests) (map eff:octets->hex digests))
                 (rayon-parallel-hash-batch (map eff:octets-from-string texts))))

  (declare rayon-compress-batch (eff:HasCpu :r => (List eff:Octets) * I32 -> (eff:Effect :r eff:RuntimeError (List eff:Octets))))
  (define (rayon-compress-batch inputs level)
    "Compress every item in `inputs` via `RayonCpu` at Zstd `level` (`-7..=22`)."
    (do
      (eff:require (and (>= level +min-zstd-level+) (<= level +max-zstd-level+))
                   (eff:RtInvalidArg "rayon-compress-batch: level must be in -7..=22"))
      (match inputs
        ((Nil) (eff:eff-succeed Nil))
        (_
         (let ((item-count (eff:list-count inputs))
               (ok-list    (the ((List eff:Octets) -> (Result eff:RuntimeError (List eff:Octets))) Ok))
               (err-proto  (the (String -> (Result eff:RuntimeError (List eff:Octets))) (fn (m) (Err (eff:RtProtocolError m))))))
           (do
             (flat <- (%rayon-await-octets
                       "rayon-submit-compress-batch"
                       (fn (e op-id)
                         (let ((rt (eff:runtime-handle-raw (eff:cpu-handle e))))
                           (lisp (-> I32) (rt op-id inputs level)
                             (ffi:rayon-submit-compress-batch rt op-id inputs level))))))
             (eff:eff-try-sync
              (fn () (lisp (-> (Result eff:RuntimeError (List eff:Octets)))
                           (flat item-count ok-list err-proto)
                       (pool:unpack-compress-batch flat item-count ok-list err-proto)))))))))))
