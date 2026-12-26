;;;; cl/effect_tokio/clock.lisp
;;;;
;;;; `PreparedTokioClock` instants, deadlines, cooperative async sleep/timeout,
;;;; debounce, interval, and cron scheduling over `mandrill-ffi` + `EventRing`.

(in-package #:effect-tokio)

(eff:def-env TokioRuntimeEnv ()
  :ctor make-tokio-runtime-env
  :capabilities (:runtime :clock :blocking :cancellation))

(coalton-toplevel

  ;; Monotonic instants & deadlines --------------------------------------------

  (derive Eq Ord)
  (define-type TokioInstant (%TokioInstant U64))

  (declare instant-from-nanos (U64 -> TokioInstant))
  (define (instant-from-nanos ns) (%TokioInstant ns))

  (declare instant-nanos (TokioInstant -> U64))
  (define (instant-nanos inst) (match inst ((%TokioInstant ns) ns)))

  (declare instant-add-duration (TokioInstant * eff:Duration -> TokioInstant))
  (define (instant-add-duration inst dur)
    (%TokioInstant (+ (instant-nanos inst) (eff:duration-as-nanos dur))))

  (declare instant-checked-duration-since (TokioInstant * TokioInstant -> (Optional eff:Duration)))
  (define (instant-checked-duration-since later earlier)
    (let ((a (instant-nanos later))
          (b (instant-nanos earlier)))
      (if (>= a b) (Some (eff:duration-nanos (- a b))) None)))

  (declare instant-duration-since (TokioInstant * TokioInstant -> eff:Duration))
  (define (instant-duration-since later earlier)
    (eff:opt-or (eff:duration-zero) (instant-checked-duration-since later earlier)))

  (derive Eq Ord)
  (define-type TokioDeadline (%TokioDeadline U64))

  (declare deadline-nanos (TokioDeadline -> U64))
  (define (deadline-nanos dl) (match dl ((%TokioDeadline ns) ns)))

  (declare deadline-from-instant (TokioInstant -> TokioDeadline))
  (define (deadline-from-instant inst) (%TokioDeadline (instant-nanos inst)))

  ;; Monotonic clock instant, deadlines, & measurement -------------------------
  ;; (Timestamps, sleep, timeout, retry, & repeat live canonically in `#:effect`.)

  (declare tokio-now (eff:HasClock :r => Void -> (eff:Effect :r eff:RuntimeError TokioInstant)))
  (define (tokio-now)
    (eff:eff-map %TokioInstant (eff:clock-now-ns)))

  (declare deadline-after (eff:HasClock :r => eff:Duration -> (eff:Effect :r eff:RuntimeError TokioDeadline)))
  (define (deadline-after dur)
    (eff:eff-map (fn (now) (deadline-from-instant (instant-add-duration now dur)))
                 (tokio-now)))

  (declare deadline-remaining (eff:HasClock :r => TokioDeadline -> (eff:Effect :r eff:RuntimeError eff:Duration)))
  (define (deadline-remaining dl)
    (eff:eff-map
     (fn (now-ns)
       (let ((target (deadline-nanos dl)))
         (if (> target now-ns) (eff:duration-nanos (- target now-ns)) (eff:duration-zero))))
     (eff:clock-now-ns)))

  (declare deadline-expired? (eff:HasClock :r => TokioDeadline -> (eff:Effect :r eff:RuntimeError Boolean)))
  (define (deadline-expired? dl)
    (eff:eff-map (fn (now-ns) (>= now-ns (deadline-nanos dl))) (eff:clock-now-ns)))

  (declare tokio-measure (eff:HasClock :r => (eff:Effect :r eff:RuntimeError :a) -> (eff:Effect :r eff:RuntimeError (Tuple eff:Duration :a))))
  (define (tokio-measure eff-prog)
    (do
      (start <- (tokio-now))
      (val   <- eff-prog)
      (end   <- (tokio-now))
      (eff:eff-succeed (Tuple (instant-duration-since end start) val)))))

;; Cooperative debounce --------------------------------------------------------

(eff:def-record TokioDebouncer ()
  (:deb-window  eff:Duration                                        :accessor debouncer-window)
  (:deb-gen     (eff:Ref :u64)                                      :accessor %debouncer-gen)
  (:deb-pending (eff:Ref (:opt (eff:Fiber eff:RuntimeError :unit))) :accessor %debouncer-pending))

(coalton-toplevel

  (declare make-debouncer (eff:Duration -> (eff:Effect :r eff:RuntimeError TokioDebouncer)))
  (define (make-debouncer window)
    (do
      (eff:require (> (eff:duration-as-nanos window) 0)
                   (eff:RtInvalidConfig "make-debouncer: window duration must be > 0"))
      (gen-ref  <- (eff:ref-make (the U64 0)))
      (pend-ref <- (eff:ref-make None))
      (eff:eff-succeed (TokioDebouncer window gen-ref pend-ref))))

  (declare %interrupt-opt-fiber ((Optional (eff:Fiber eff:RuntimeError Unit)) -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (%interrupt-opt-fiber opt)
    (match opt
      ((Some fib) (eff:eff-void (eff:fiber-interrupt fib)))
      ((None)     (eff:eff-unit))))

  (declare debouncer-cancel (TokioDebouncer -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (debouncer-cancel deb)
    (do
      (eff:ref-update (.deb-gen deb) (fn (n) (+ n 1)))
      (prev-opt <- (eff:ref-modify (.deb-pending deb) (fn (cur) (Tuple cur None))))
      (%interrupt-opt-fiber prev-opt)))

  (declare debouncer-schedule (eff:HasClock :r => eff:Scope * TokioDebouncer * (eff:Effect :r eff:RuntimeError Unit) -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (debouncer-schedule sc deb action)
    (do
      (gen      <- (eff:ref-modify (.deb-gen deb) (fn (n) (let ((nxt (+ n 1))) (Tuple nxt nxt)))))
      (prev-opt <- (eff:ref-modify (.deb-pending deb) (fn (cur) (Tuple cur None))))
      (%interrupt-opt-fiber prev-opt)
      (fib <- (eff:fork-in-scope
               sc
               (do
                 (eff:clock-sleep (.deb-window deb))
                 (cur-gen <- (eff:ref-get (.deb-gen deb)))
                 (if (== cur-gen gen) action (eff:eff-unit)))))
      (cur-gen <- (eff:ref-get (.deb-gen deb)))
      (if (== cur-gen gen)
          (eff:ref-set (.deb-pending deb) (Some fib))
          (eff:eff-void (eff:fiber-interrupt fib)))))

  (define (%debounce-drain-loop window q latest)
    (do
      (timed <- (eff:eff-timeout window (eff:queue-take q)))
      (match timed
        ((Some (Some newer)) (%debounce-drain-loop window q newer))
        (_                   (eff:eff-succeed latest)))))

  (declare tokio-debounce-latest (eff:HasClock :r => eff:Duration * (eff:Queue :a) -> (eff:Effect :r eff:RuntimeError (Optional :a))))
  (define (tokio-debounce-latest window q)
    (do
      (eff:require (> (eff:duration-as-nanos window) 0)
                   (eff:RtInvalidConfig "tokio-debounce-latest: window duration must be > 0"))
      (first-opt <- (eff:queue-take q))
      (match first-opt
        ((None)           (eff:eff-succeed None))
        ((Some first-val) (eff:eff-map Some (%debounce-drain-loop window q first-val))))))

  ;; Fixed-interval & cron helpers ---------------------------------------------

  (declare %interval-loop (eff:HasClock :r => eff:Duration * UFix * UFix * TokioInstant * (UFix -> (eff:Effect :r eff:RuntimeError Unit)) -> (eff:Effect :r eff:RuntimeError UFix)))
  (define (%interval-loop interval idx max-ticks next-inst action)
    (if (>= idx max-ticks)
        (eff:eff-succeed idx)
        (do
          (action idx)
          (let next-idx = (+ idx 1))
          (if (>= next-idx max-ticks)
              (eff:eff-succeed next-idx)
              (do
                (let target = (instant-add-duration next-inst interval))
                (rem-dur <- (deadline-remaining (deadline-from-instant target)))
                (eff:clock-sleep rem-dur)
                (%interval-loop interval next-idx max-ticks target action))))))

  (declare tokio-schedule-interval (eff:HasClock :r => eff:Duration * UFix * (UFix -> (eff:Effect :r eff:RuntimeError Unit)) -> (eff:Effect :r eff:RuntimeError UFix)))
  (define (tokio-schedule-interval interval max-ticks action)
    (do
      (eff:require (> (eff:duration-as-nanos interval) 0)
                   (eff:RtInvalidConfig "tokio-schedule-interval: interval must be > 0"))
      (eff:require (> max-ticks 0)
                   (eff:RtInvalidConfig "tokio-schedule-interval: max-ticks must be >= 1"))
      (start-inst <- (tokio-now))
      (%interval-loop interval 0 max-ticks start-inst action)))

  (declare tokio-schedule-cron ((eff:HasRuntime :r) (eff:HasClock :r) => eff:CronExpr * I64 * (I64 -> (eff:Effect :r eff:RuntimeError Unit)) -> (eff:Effect :r eff:RuntimeError I64)))
  (define (tokio-schedule-cron expr now-epoch-ms action)
    (do
      (next-ms <- (eff:cron-next-utc expr now-epoch-ms))
      (let delta = (- next-ms now-epoch-ms))
      (if (> delta 0)
          (eff:clock-sleep (eff:duration-millis (lisp (-> U64) (delta) delta)))
          (eff:eff-check-interrupt))
      (action next-ms)
      (eff:eff-succeed next-ms))))

;; Phase R9 Nanosecond Timers, `PreparedTokioDeadline`, `TestWallClock`, & `PreparedTestClock`

(eff:def-id PreparedDeadline  :u64 :sealed cl:t :raw prepared-deadline-id   :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)
(eff:def-id PreparedTestClock :u64 :sealed cl:t :raw prepared-test-clock-id :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)

(eff:def-ffi-effect test-wall-clock-set-ms ((epoch-ms :i64) -> :unit)
  :cap eff:HasClock :handle eff:clock-handle :status cl:t
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "test-wall-clock-set-ms"
  :lisp (ffi:tokio-test-wall-clock-set-ms rt-raw epoch-ms))

(eff:def-ffi-effect test-wall-clock-advance-ms ((delta-ms :u64) -> :i64)
  :cap eff:HasClock :handle eff:clock-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "test-wall-clock-advance-ms"
  :lisp (ffi:tokio-test-wall-clock-advance-ms rt-raw delta-ms))

(eff:def-ffi-effect test-wall-clock-clear (-> :unit)
  :cap eff:HasClock :handle eff:clock-handle :status cl:t
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "test-wall-clock-clear"
  :lisp (ffi:tokio-test-wall-clock-clear rt-raw))

(coalton-toplevel

  (declare tokio-sleep-ns (eff:HasClock :r => U64 -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (tokio-sleep-ns delay-ns)
    "Cooperatively sleep for exact `delay-ns` nanoseconds via `PreparedTokioClock`."
    (if (== delay-ns 0)
        (eff:eff-check-interrupt)
        (do
          (rt-raw <- (eff:asks-rt eff:clock-handle))
          (ev <- (eff:eff-interruptible
                  (eff:await-runtime-op
                   (fn (_ op-id)
                     (lisp (-> I32) (rt-raw op-id delay-ns)
                       (ffi:tokio-submit-timer-ns rt-raw op-id delay-ns))))))
          (let st = (eff:async-event-status ev))
          (if (== st 0)
              (eff:eff-unit)
              (eff:eff-fail
               (eff:runtime-error-from-status
                st (eff:runtime-last-error-detail rt-raw st "tokio-sleep-ns")))))))

  ;; `PreparedTokioDeadline` handles (runtime-bound time domain) ---------------

  (declare prepared-deadline-after-ns (eff:HasClock :r => U64 -> (eff:Effect :r eff:RuntimeError PreparedDeadline)))
  (define (prepared-deadline-after-ns delay-ns)
    (do
      (rt-raw <- (eff:asks-rt eff:clock-handle))
      (id <- (eff:from-ffi-rt eff:runtime-error-from-status rt-raw "prepared-deadline-after-ns"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw delay-ns)
                        (rt:ffi-result (ffi:tokio-deadline-after-ns rt-raw delay-ns))))))
      (eff:eff-succeed (%PreparedDeadline id))))

  (declare prepared-deadline-after (eff:HasClock :r => eff:Duration -> (eff:Effect :r eff:RuntimeError PreparedDeadline)))
  (define (prepared-deadline-after dur)
    (prepared-deadline-after-ns (eff:duration-as-nanos dur)))

  (declare prepared-deadline-elapsed? (eff:HasClock :r => PreparedDeadline -> (eff:Effect :r eff:RuntimeError Boolean)))
  (define (prepared-deadline-elapsed? dl)
    (let ((dl-id (prepared-deadline-id dl)))
      (do
        (rt-raw <- (eff:asks-rt eff:clock-handle))
        (eff:from-ffi-rt eff:runtime-error-from-status rt-raw "prepared-deadline-elapsed?"
          (fn () (lisp (-> (Result I32 Boolean)) (rt-raw dl-id)
                   (rt:ffi-result (ffi:tokio-deadline-has-elapsed rt-raw dl-id))))))))

  (declare prepared-deadline-release (eff:HasClock :r => PreparedDeadline -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (prepared-deadline-release dl)
    (let ((dl-id (prepared-deadline-id dl)))
      (do
        (rt-raw <- (eff:asks-rt eff:clock-handle))
        (eff:from-ffi-rt eff:runtime-error-from-status rt-raw "prepared-deadline-release"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw dl-id)
                   (rt:ffi-status (ffi:tokio-deadline-release rt-raw dl-id))))))))

  (declare prepared-deadline-sleep (eff:HasClock :r => PreparedDeadline -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (prepared-deadline-sleep dl)
    "Cooperatively sleep until `PreparedDeadline` `dl` elapses in its owning runtime's time domain."
    (let ((dl-id (prepared-deadline-id dl)))
      (do
        (rt-raw <- (eff:asks-rt eff:clock-handle))
        (ev <- (eff:eff-interruptible
                (eff:await-runtime-op
                 (fn (_ op-id)
                   (lisp (-> I32) (rt-raw op-id dl-id)
                     (ffi:tokio-submit-sleep-until rt-raw op-id dl-id))))))
        (let st = (eff:async-event-status ev))
        (if (== st 0)
            (eff:eff-unit)
            (eff:eff-fail
             (eff:runtime-error-from-status
              st (eff:runtime-last-error-detail rt-raw st "prepared-deadline-sleep")))))))

  (declare with-prepared-deadline
           (eff:HasClock :r => eff:Duration * (PreparedDeadline -> (eff:Effect :r eff:RuntimeError :a))
            -> (eff:Effect :r eff:RuntimeError :a)))
  (define (with-prepared-deadline dur use-fn)
    (eff:eff-bracket
     (prepared-deadline-after dur)
     (fn (dl _) (eff:eff-ignore (prepared-deadline-release dl)))
     use-fn))

  ;; Regional deterministic `effect::PreparedTestClock` ------------------------

  (declare test-clock-create (eff:HasClock :r => U64 * U32 * U32 -> (eff:Effect :r eff:RuntimeError PreparedTestClock)))
  (define (test-clock-create initial-ns timers advances)
    (do
      (rt-raw <- (eff:asks-rt eff:clock-handle))
      (id <- (eff:from-ffi-rt eff:runtime-error-from-status rt-raw "test-clock-create"
               (fn () (lisp (-> (Result I32 U64)) (rt-raw initial-ns timers advances)
                        (rt:ffi-result (ffi:tokio-test-clock-create rt-raw initial-ns timers advances))))))
      (eff:eff-succeed (%PreparedTestClock id))))

  (declare test-clock-now-ns (eff:HasClock :r => PreparedTestClock -> (eff:Effect :r eff:RuntimeError U64)))
  (define (test-clock-now-ns clk)
    (let ((cid (prepared-test-clock-id clk)))
      (do
        (rt-raw <- (eff:asks-rt eff:clock-handle))
        (eff:from-ffi-rt eff:runtime-error-from-status rt-raw "test-clock-now-ns"
          (fn () (lisp (-> (Result I32 U64)) (rt-raw cid)
                   (rt:ffi-result (ffi:tokio-test-clock-now-ns rt-raw cid))))))))

  (declare test-clock-pending (eff:HasClock :r => PreparedTestClock -> (eff:Effect :r eff:RuntimeError UFix)))
  (define (test-clock-pending clk)
    (let ((cid (prepared-test-clock-id clk)))
      (do
        (rt-raw <- (eff:asks-rt eff:clock-handle))
        (eff:from-ffi-rt eff:runtime-error-from-status rt-raw "test-clock-pending"
          (fn () (lisp (-> (Result I32 UFix)) (rt-raw cid)
                   (rt:ffi-result (ffi:tokio-test-clock-pending rt-raw cid))))))))

  (declare test-clock-advance-ns (eff:HasClock :r => PreparedTestClock * U64 -> (eff:Effect :r eff:RuntimeError U64)))
  (define (test-clock-advance-ns clk delta-ns)
    (let ((cid (prepared-test-clock-id clk)))
      (do
        (rt-raw <- (eff:asks-rt eff:clock-handle))
        (eff:from-ffi-rt eff:runtime-error-from-status rt-raw "test-clock-advance-ns"
          (fn () (lisp (-> (Result I32 U64)) (rt-raw cid delta-ns)
                   (rt:ffi-result (ffi:tokio-test-clock-advance-ns rt-raw cid delta-ns))))))))

  (declare test-clock-sleep-ns (eff:HasClock :r => PreparedTestClock * U64 -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (test-clock-sleep-ns clk delay-ns)
    (let ((cid (prepared-test-clock-id clk)))
      (do
        (rt-raw <- (eff:asks-rt eff:clock-handle))
        (ev <- (eff:eff-interruptible
                (eff:await-runtime-op
                 (fn (_ op-id)
                   (lisp (-> I32) (rt-raw cid op-id delay-ns)
                     (ffi:tokio-test-clock-submit-sleep-ns rt-raw cid op-id delay-ns))))))
        (let st = (eff:async-event-status ev))
        (if (== st 0)
            (eff:eff-unit)
            (eff:eff-fail
             (eff:runtime-error-from-status
              st (eff:runtime-last-error-detail rt-raw st "test-clock-sleep-ns")))))))

  (declare test-clock-destroy (eff:HasClock :r => PreparedTestClock -> (eff:Effect :r eff:RuntimeError Unit)))
  (define (test-clock-destroy clk)
    (let ((cid (prepared-test-clock-id clk)))
      (do
        (rt-raw <- (eff:asks-rt eff:clock-handle))
        (eff:from-ffi-rt eff:runtime-error-from-status rt-raw "test-clock-destroy"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw cid)
                   (rt:ffi-status (ffi:tokio-test-clock-destroy rt-raw cid))))))))

  (declare with-test-clock
           (eff:HasClock :r => U64 * U32 * U32 * (PreparedTestClock -> (eff:Effect :r eff:RuntimeError :a))
            -> (eff:Effect :r eff:RuntimeError :a)))
  (define (with-test-clock initial-ns timers advances use-fn)
    (eff:eff-bracket
     (test-clock-create initial-ns timers advances)
     (fn (clk _) (eff:eff-ignore (test-clock-destroy clk)))
     use-fn)))
