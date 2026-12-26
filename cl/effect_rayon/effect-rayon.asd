;;;; cl/effect_rayon/effect-rayon.asd
;;;;
;;;; Coalton 0.2 parallel CPU execution package mirroring `crates/effect_rayon`:
;;;; - `rust-cpu.lisp`: async-submit Rust CPU jobs (SHA-256, Zstd compress/decompress,
;;;;   parallel SHA-256 hash batches) onto Rust's regional `RayonCpu` pool via
;;;;   `mandrill-ffi:rayon-submit-job` -> `EventRing` (`RayonCpuComplete`), releasing
;;;;   pinned payload handles uninterruptibly via `effect:async-event-release-payload`.
;;;; - `lisp-pool.lisp` + `lisp-cpu.lisp`: dedicated bounded SBCL `sb-thread`
;;;;   (`bordeaux-threads`) CPU worker pool for pure Coalton/Lisp CPU work — NEVER
;;;;   crossing foreign Rust Rayon OS threads into SBCL.

(asdf:defsystem "effect-rayon"
  :description "Statically typed Rust RayonCpu async offload and bounded SBCL sb-thread LispCpuPool over libmandrill_runtime."
  :version "0.1.0"
  :depends-on ("coalton"
               "effect"
               "mandrill-ffi"
               "bordeaux-threads")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components
  ((:file "package")
   (:file "lisp-pool")
   (:file "rust-cpu")
   (:file "lisp-cpu")))
