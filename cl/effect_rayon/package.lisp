;;;; cl/effect_rayon/package.lisp
;;;;
;;;; Package definitions for `#:effect-rayon-internal` (bounded SBCL `sb-thread`
;;;; CPU pool & wire framing helpers) and `#:effect-rayon` (public Coalton 0.2 API).

(defpackage #:effect-rayon-internal
  (:use #:cl)
  (:export
   ;; `ParallelHashBatch` & `CompressBatch` wire unpacking helpers (`lisp-pool.lisp`)
   #:unpack-hash-batch-digests
   #:unpack-compress-batch

   ;; Bounded SBCL `sb-thread` CPU worker pool (`lisp-pool.lisp`)
   #:make-lisp-cpu-pool
   #:lisp-cpu-pool-submit-wait
   #:lisp-cpu-pool-try-submit-wait
   #:lisp-cpu-pool-shutdown
   #:lisp-cpu-pool-closed-p
   #:lisp-cpu-pool-stats))

(defpackage #:effect-rayon
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:rt #:effect-internal)
   (#:pool #:effect-rayon-internal)
   (#:ffi #:mandrill-ffi))
  (:export
   ;; Standalone Rayon capability environment (`HasRuntime`, `HasCpu`, `HasCancellation`)
   #:RayonRuntimeEnv
   #:make-rayon-runtime-env

   ;; Rust regional `RayonCpu` parallel jobs (`rust-cpu.lisp`)
   #:RayonJobKind
   #:RayonSha256
   #:RayonZstdCompress
   #:RayonZstdDecompress
   #:RayonParallelHashBatch
   #:rayon-job-kind-code
   #:rayon-job-kind-from-code
   #:rayon-worker-count
   #:rayon-active
   #:rayon-submit-raw
   #:rayon-read-result
   #:rayon-sha256
   #:rayon-sha256-string
   #:rayon-zstd-compress
   #:rayon-zstd-decompress
   #:rayon-zstd-compress-ex
   #:rayon-zstd-decompress-ex
   #:rayon-parallel-hash-batch
   #:rayon-parallel-hash-strings
   #:rayon-compress-batch
   #:rayon-prepared-run

   ;; Dedicated bounded SBCL `sb-thread` pure-Lisp CPU worker pool (`lisp-cpu.lisp`)
   #:LispCpuError
   #:LispCpuInvalidConfig
   #:LispCpuQueueFull
   #:LispCpuPoolClosed
   #:lisp-cpu-error-message
   #:LispCpuComputeError
   #:PoolError
   #:ComputeError
   #:LispCpuPoolConfig
   #:make-lisp-cpu-pool-config
   #:lisp-cpu-config
   #:lisp-cpu-pool-config-workers
   #:lisp-cpu-pool-config-queue-capacity
   #:LispCpuPoolStats
   #:lisp-cpu-stats-worker-count
   #:lisp-cpu-stats-queue-capacity
   #:lisp-cpu-stats-queued-count
   #:lisp-cpu-stats-active-workers
   #:lisp-cpu-stats-completed-jobs
   #:lisp-cpu-stats-failed-jobs
   #:lisp-cpu-stats-closed?
   #:LispCpuPool
   #:lisp-cpu-pool-start
   #:lisp-cpu-pool-shutdown
   #:lisp-cpu-pool-scoped
   #:with-lisp-cpu-pool
   #:lisp-cpu-pool-closed?
   #:lisp-cpu-pool-stats
   #:lisp-cpu-run
   #:lisp-cpu-try-run
   #:lisp-cpu-run-result
   #:lisp-cpu-map-parallel))
