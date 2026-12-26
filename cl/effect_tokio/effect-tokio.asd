;;;; cl/effect_tokio/effect-tokio.asd
;;;;
;;;; Coalton 0.2 bindings over `crates/effect_tokio` (`PreparedTokioClock` timers,
;;;; deadlines, sleep, timeout, debounce, interval/cron scheduling, and `TokioBlocking`
;;;; bounded file I/O offload) routed strictly through `mandrill-ffi` -> `libmandrill_runtime`
;;;; (ZERO raw `cffi`, ZERO foreign-thread callbacks into SBCL).

(asdf:defsystem "effect-tokio"
  :description "Statically typed PreparedTokioClock timers/deadlines/timeout/debounce/schedule and TokioBlocking I/O offload over libmandrill_runtime."
  :version "0.1.0"
  :depends-on ("coalton"
               "effect"
               "mandrill-ffi")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components
  ((:file "package")
   (:file "clock")
   (:file "blocking")))
