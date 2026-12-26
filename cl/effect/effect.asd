;;;; cl/effect/effect.asd
;;;;
;;;; Core Coalton 0.2 Effect :r :e :a library mirroring `crates/effect`.
;;;; Brain, typing, composition, and cooperative fiber scheduling live in SBCL/Coalton;
;;;; all external/runtime I/O, clocks, cron, regional caching, CSPRNG, JSON writers,
;;;; metrics, and outbound HTTP route strictly through `mandrill-ffi` -> `libmandrill_runtime`.

(asdf:defsystem "effect"
  :description "Statically typed Effect :r :e :a, 5-channel Exit, Scope, Fibers, Concurrency, Schema, Schedule, Regional Cache, Services, Outbound HTTP Client, and Compile-Time Budget Verification in SBCL 2.6 + Coalton 0.2"
  :version "0.1.0"
  :depends-on ("coalton"
               "mandrill-formal-kernels"
               "mandrill-ffi"
               "babel"
               "alexandria"
               "bordeaux-threads")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components
  ((:file "package")
   (:file "macro-foundry")
   (:file "macros")
   (:file "runtime-ffi")
   (:file "trampoline")
   (:file "sync-primitives")
   (:file "json-codec")
   (:file "exit")
   (:file "effect")
   (:file "scope")
   (:file "capabilities")
   (:file "fiber")
   (:file "concurrency")
   (:file "prepared-concurrency")
   (:file "schema")
   (:file "data-ops")
   (:file "schedule")
   (:file "cache")
   (:file "services")
   (:file "memory-pools")
   (:file "http-client")
   (:file "budget")
   (:file "engines")))
