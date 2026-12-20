;;;; Negative Proof #5: Under-budgeted memory partition in `effect-budget:verified-budget`.
;;;;
;;;; Enforcing layer: `cl/effect/budget.lisp` -> `libmandrill_comptime_v1`
;;;; (`mandrill-ffi:compute-demand` & `mandrill-ffi:query-*-demand`).
;;;; Expected compile-time diagnostic substring: "is below exact Rust demand"

(cl:defpackage #:mandrill-neg-05
  (:use #:cl))

(cl:in-package #:mandrill-neg-05)

;; Deliberate compile-time error: 16-byte partitions violate exact Rust demand floors.
(defparameter *neg-05-underbudgeted*
  (effect-budget:verified-budget
   :process-bytes            (effect:bytes 16 b)
   :event-ring-capacity      64
   :event-ring-producers     4
   :event-ring-takers        2
   :panic-message-bytes      (effect:bytes 256 b)
   :event-ring-bytes         (effect:bytes 16 b)
   :tokio-workers            2
   :tokio-task-admission     32
   :tokio-blocking-admission 8
   :tokio-timers             32
   :tokio-bytes              (effect:bytes 16 b)
   :error-detail-bytes       (effect:bytes 512 b)
   :diagnostic-capacity      16))
