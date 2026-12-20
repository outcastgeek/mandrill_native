;;;; cl/effect_tokio/package.lisp
;;;;
;;;; Public Coalton 0.2 package `#:effect-tokio` mirroring `crates/effect_tokio`.

(defpackage #:effect-tokio
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:rt #:effect-internal)
   (#:ffi #:mandrill-ffi)
   (#:str #:coalton/string)
   (#:int #:coalton/math/integral))
  (:export
   ;; Standalone Tokio capability environment (`HasRuntime`, `HasClock`, `HasBlocking`, `HasCancellation`)
   #:TokioRuntimeEnv
   #:make-tokio-runtime-env

   ;; Monotonic instants & deadlines (`clock.lisp`)
   #:TokioInstant
   #:instant-from-nanos
   #:instant-nanos
   #:instant-add-duration
   #:instant-duration-since
   #:instant-checked-duration-since
   #:TokioDeadline
   #:deadline-from-instant
   #:deadline-nanos
   #:deadline-after
   #:deadline-remaining
   #:deadline-expired?

   ;; `PreparedTokioClock` instants, measurement, debounce, interval, & cron (`clock.lisp`)
   ;; (Timestamps, sleep, timeout, retry, & repeat live canonically in `#:effect`)
   #:tokio-now
   #:tokio-measure
   #:TokioDebouncer
   #:make-debouncer
   #:debouncer-window
   #:debouncer-schedule
   #:debouncer-cancel
   #:tokio-debounce-latest
   #:tokio-schedule-interval
   #:tokio-schedule-cron

   ;; `TokioBlocking` bounded file I/O offload (`blocking.lisp`)
   #:BlockingFileRead
   #:blocking-file-read
   #:blocking-file-read-path
   #:blocking-file-read-max-bytes
   #:BlockingReadOutcome
   #:blocking-read-bytes
   #:blocking-read-length
   #:blocking-read-resource-id
   #:blocking-read-file-outcome
   #:blocking-read-file-bytes
   #:blocking-read-file-utf8))
