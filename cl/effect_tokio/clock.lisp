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
