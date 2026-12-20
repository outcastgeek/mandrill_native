;;;; CFFI bindings for `crates/effect_tokio` (`PreparedTokioClock` & `TokioBlocking` offload).

(in-package #:mandrill-ffi)

(def-rt-cfun "mandrill_tokio_clock_now_ns" %tokio-clock-now-ns
  ((runtime :pointer) (out-ns :pointer)))

(def-rt-cfun "mandrill_tokio_clock_utc_ms" %tokio-clock-utc-ms
  ((runtime :pointer) (out-utc-ms :pointer)))

(def-rt-cfun "mandrill_tokio_submit_timer" %tokio-submit-timer
  ((runtime :pointer) (op-id :uint64) (delay-ms :uint64)))

(def-rt-cfun "mandrill_tokio_submit_blocking_file_read" %tokio-submit-blocking-file-read
  ((runtime :pointer) (op-id :uint64)
   (path-ptr :pointer) (path-len mandrill-usize) (max-bytes mandrill-usize)))

(defun tokio-clock-now-ns (runtime)
  "Query monotonic nanoseconds elapsed on `PreparedTokioClock`. Returns `(values status ns-or-nil)`."
  (with-out-scalar (out-ns :uint64)
    (%tokio-clock-now-ns runtime out-ns)))

(defun tokio-clock-utc-ms (runtime)
  "Query current wall-clock UTC time in signed Unix epoch milliseconds. Returns `(values status utc-ms-or-nil)`."
  (with-out-scalar (out-utc-ms :int64)
    (%tokio-clock-utc-ms runtime out-utc-ms)))

(defun tokio-submit-timer (runtime op-id delay-ms)
  "Submit an async `PreparedTokioClock` timer completing on `EventRing` as `TimerFired(op-id)`."
  (%tokio-submit-timer runtime op-id delay-ms))

(defun tokio-submit-blocking-file-read (runtime op-id path max-bytes)
  "Submit a bounded `TokioBlocking` file read completing on `EventRing` as `BlockingOpComplete(op-id)`."
  (with-utf8-foreign-slice (p-ptr p-len path)
    (%tokio-submit-blocking-file-read runtime op-id p-ptr p-len max-bytes)))
