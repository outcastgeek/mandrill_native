;;;; CFFI bindings for `crates/effect_tokio`:
;;;; `PreparedTokioClock` (ms/ns timers, `PreparedTokioDeadline`), `TestWallClock`,
;;;; `PreparedTestClock`, `TokioTasks` / `TokioBlocking` activity, and cancel-aware
;;;; `TokioBlocking` filesystem operations (read, atomic write, metadata).

(in-package #:mandrill-ffi)

;; Raw C-ABI Entrypoints ------------------------------------------------------

(def-rt-cfun "mandrill_tokio_clock_now_ns" %tokio-clock-now-ns
  ((runtime :pointer) (out-ns :pointer)))

(def-rt-cfun "mandrill_tokio_clock_utc_ms" %tokio-clock-utc-ms
  ((runtime :pointer) (out-utc-ms :pointer)))

(def-rt-cfun "mandrill_tokio_submit_timer" %tokio-submit-timer
  ((runtime :pointer) (op-id :uint64) (delay-ms :uint64)))

(def-rt-cfun "mandrill_tokio_submit_timer_ns" %tokio-submit-timer-ns
  ((runtime :pointer) (op-id :uint64) (delay-ns :uint64)))

(def-rt-cfun "mandrill_tokio_deadline_after_ns" %tokio-deadline-after-ns
  ((runtime :pointer) (delay-ns :uint64) (out-deadline-id :pointer)))

(def-rt-cfun "mandrill_tokio_deadline_has_elapsed" %tokio-deadline-has-elapsed
  ((runtime :pointer) (deadline-id :uint64) (out-elapsed :pointer)))

(def-rt-cfun "mandrill_tokio_deadline_release" %tokio-deadline-release
  ((runtime :pointer) (deadline-id :uint64)))

(def-rt-cfun "mandrill_tokio_submit_sleep_until" %tokio-submit-sleep-until
  ((runtime :pointer) (op-id :uint64) (deadline-id :uint64)))

(def-rt-cfun "mandrill_tokio_test_wall_clock_set_ms" %tokio-test-wall-clock-set-ms
  ((runtime :pointer) (epoch-ms :int64)))

(def-rt-cfun "mandrill_tokio_test_wall_clock_advance_ms" %tokio-test-wall-clock-advance-ms
  ((runtime :pointer) (delta-ms :uint64) (out-epoch-ms :pointer)))

(def-rt-cfun "mandrill_tokio_test_wall_clock_clear" %tokio-test-wall-clock-clear
  ((runtime :pointer)))

(def-rt-cfun "mandrill_tokio_test_clock_create" %tokio-test-clock-create
  ((runtime :pointer) (initial-ns :uint64) (timers :uint32) (advances :uint32)
   (out-clock-id :pointer)))

(def-rt-cfun "mandrill_tokio_test_clock_now_ns" %tokio-test-clock-now-ns
  ((runtime :pointer) (clock-id :uint64) (out-ns :pointer)))

(def-rt-cfun "mandrill_tokio_test_clock_pending" %tokio-test-clock-pending
  ((runtime :pointer) (clock-id :uint64) (out-pending :pointer)))

(def-rt-cfun "mandrill_tokio_test_clock_advance_ns" %tokio-test-clock-advance-ns
  ((runtime :pointer) (clock-id :uint64) (delta-ns :uint64) (out-ns :pointer)))

(def-rt-cfun "mandrill_tokio_test_clock_submit_sleep_ns" %tokio-test-clock-submit-sleep-ns
  ((runtime :pointer) (clock-id :uint64) (op-id :uint64) (delay-ns :uint64)))

(def-rt-cfun "mandrill_tokio_test_clock_destroy" %tokio-test-clock-destroy
  ((runtime :pointer) (clock-id :uint64)))

(def-rt-cfun "mandrill_tokio_tasks_active" %tokio-tasks-active
  ((runtime :pointer) (out-active :pointer)))

(def-rt-cfun "mandrill_tokio_blocking_active" %tokio-blocking-active
  ((runtime :pointer) (out-active :pointer)))

(def-rt-cfun "mandrill_tokio_submit_blocking_file_read" %tokio-submit-blocking-file-read
  ((runtime :pointer) (op-id :uint64)
   (path-ptr :pointer) (path-len mandrill-usize) (max-bytes mandrill-usize)))

(def-rt-cfun "mandrill_tokio_submit_blocking_file_write_atomic" %tokio-submit-blocking-file-write-atomic
  ((runtime :pointer) (op-id :uint64)
   (path-ptr :pointer) (path-len mandrill-usize)
   (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_tokio_submit_blocking_file_metadata" %tokio-submit-blocking-file-metadata
  ((runtime :pointer) (op-id :uint64)
   (path-ptr :pointer) (path-len mandrill-usize)))

;; Public High-Level Wrappers -------------------------------------------------

(defun tokio-clock-now-ns (runtime)
  "Query monotonic nanoseconds elapsed on `PreparedTokioClock`. Returns `(values status ns-or-nil)`."
  (with-out-scalar (out-ns :uint64)
    (%tokio-clock-now-ns runtime out-ns)))

(defun tokio-clock-utc-ms (runtime)
  "Query current wall-clock UTC time in signed Unix epoch milliseconds. Returns `(values status utc-ms-or-nil)`."
  (with-out-scalar (out-utc-ms :int64)
    (%tokio-clock-utc-ms runtime out-utc-ms)))

(defun tokio-submit-timer (runtime op-id delay-ms)
  "Submit an async `PreparedTokioClock` timer (ms) completing on `EventRing` as `TimerFired(op-id)`."
  (%tokio-submit-timer runtime op-id delay-ms))

(defun tokio-submit-timer-ns (runtime op-id delay-ns)
  "Submit an async `PreparedTokioClock` timer (ns) completing on `EventRing` as `TimerFired(op-id)`."
  (%tokio-submit-timer-ns runtime op-id delay-ns))

(defun tokio-deadline-after-ns (runtime delay-ns)
  "Create a `PreparedTokioDeadline` DELAY-NS from now in RUNTIME's time domain."
  (with-out-scalar (out-id :uint64)
    (%tokio-deadline-after-ns runtime delay-ns out-id)))

(defun tokio-deadline-has-elapsed (runtime deadline-id)
  "Query whether DEADLINE-ID has elapsed. Returns `(values status elapsed-bool-or-nil)`."
  (multiple-value-bind (st raw)
      (with-out-scalar (out-el :uint32)
        (%tokio-deadline-has-elapsed runtime deadline-id out-el))
    (if (= st +mandrill-status-ok+)
        (values st (not (zerop raw)))
        (values st nil))))

(defun tokio-deadline-release (runtime deadline-id)
  "Release a `PreparedTokioDeadline` handle."
  (%tokio-deadline-release runtime deadline-id))

(defun tokio-submit-sleep-until (runtime op-id deadline-id)
  "Submit a regional `PreparedTokioClock` timer sleeping until DEADLINE-ID."
  (%tokio-submit-sleep-until runtime op-id deadline-id))

(defun tokio-test-wall-clock-set-ms (runtime epoch-ms)
  "Install or set `effect::TestWallClock` at signed Unix EPOCH-MS."
  (%tokio-test-wall-clock-set-ms runtime epoch-ms))

(defun tokio-test-wall-clock-advance-ms (runtime delta-ms)
  "Advance installed `effect::TestWallClock` by DELTA-MS and return `(values status next-epoch-ms-or-nil)`."
  (with-out-scalar (out-ms :int64)
    (%tokio-test-wall-clock-advance-ms runtime delta-ms out-ms)))

(defun tokio-test-wall-clock-clear (runtime)
  "Clear any installed `effect::TestWallClock`, restoring real UTC wall-clock time."
  (%tokio-test-wall-clock-clear runtime))

(defun tokio-test-clock-create (runtime initial-ns timers advances)
  "Create a regional deterministic `effect::PreparedTestClock`. Returns `(values status clock-id-or-nil)`."
  (with-out-scalar (out-id :uint64)
    (%tokio-test-clock-create runtime initial-ns timers advances out-id)))

(defun tokio-test-clock-now-ns (runtime clock-id)
  "Query current virtual nanoseconds of `PreparedTestClock` CLOCK-ID."
  (with-out-scalar (out-ns :uint64)
    (%tokio-test-clock-now-ns runtime clock-id out-ns)))

(defun tokio-test-clock-pending (runtime clock-id)
  "Query pending timer count on `PreparedTestClock` CLOCK-ID."
  (with-out-scalar (out-pending 'mandrill-usize)
    (%tokio-test-clock-pending runtime clock-id out-pending)))

(defun tokio-test-clock-advance-ns (runtime clock-id delta-ns)
  "Advance `PreparedTestClock` CLOCK-ID by DELTA-NS. Returns `(values status new-ns-or-nil)`."
  (with-out-scalar (out-ns :uint64)
    (%tokio-test-clock-advance-ns runtime clock-id delta-ns out-ns)))

(defun tokio-test-clock-submit-sleep-ns (runtime clock-id op-id delay-ns)
  "Register a virtual sleep on `PreparedTestClock` completing as `TimerFired(op-id)`."
  (%tokio-test-clock-submit-sleep-ns runtime clock-id op-id delay-ns))

(defun tokio-test-clock-destroy (runtime clock-id)
  "Destroy a `PreparedTestClock` handle and release its sealed backing."
  (%tokio-test-clock-destroy runtime clock-id))

(defun tokio-tasks-active (runtime)
  "Query currently active admitted tasks on `TokioTasks`."
  (with-out-scalar (out-active 'mandrill-usize)
    (%tokio-tasks-active runtime out-active)))

(defun tokio-blocking-active (runtime)
  "Query currently active admitted jobs on `TokioBlocking`."
  (with-out-scalar (out-active 'mandrill-usize)
    (%tokio-blocking-active runtime out-active)))

(defun tokio-submit-blocking-file-read (runtime op-id path max-bytes)
  "Submit a bounded `TokioBlocking` file read completing on `EventRing` as `BlockingOpComplete(op-id)`."
  (with-utf8-foreign-slice (p-ptr p-len path)
    (%tokio-submit-blocking-file-read runtime op-id p-ptr p-len max-bytes)))

(defun tokio-submit-blocking-file-write-atomic (runtime op-id path data)
  "Submit a cancel-aware atomic file write (temp + fsync + rename) via `TokioBlocking`."
  (with-foreign-slices ((p-ptr p-len path :utf8)
                        (d-ptr d-len data :bytes))
    (%tokio-submit-blocking-file-write-atomic runtime op-id p-ptr p-len d-ptr d-len)))

(defun tokio-submit-blocking-file-metadata (runtime op-id path)
  "Submit a cancel-aware file metadata query via `TokioBlocking`."
  (with-utf8-foreign-slice (p-ptr p-len path)
    (%tokio-submit-blocking-file-metadata runtime op-id p-ptr p-len)))
