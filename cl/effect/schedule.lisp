;;;; cl/effect/schedule.lisp
;;;;
;;;; Typed `Duration`, Rust-backed `CronExpr`, `PreparedTokioClock` timestamps &
;;;; async timers (`clock-now-ns`, `clock-sleep`, `eff-timeout`), and composable
;;;; stateful `Schedule :r :in :out` policies (`retry`, `repeat`, backoff, jitter).

(in-package #:effect)

(def-const +seconds-per-minute+ :u64 60 "SI seconds per minute.")

(coalton-toplevel

  ;; `Duration` (Nanosecond Precision, Exact SI Conversions) ------------------

  (derive Eq Ord)
  (define-type Duration (%Duration U64))

  (declare duration-nanos (U64 -> Duration))
  (define (duration-nanos ns)    (%Duration ns))
  (declare duration-as-nanos (Duration -> U64))
  (define (duration-as-nanos d)  (match d ((%Duration ns) ns)))
  (declare duration-zero (Void -> Duration))
  (define (duration-zero)        (%Duration 0))
  (declare duration-millis (U64 -> Duration))
  (define (duration-millis ms)   (%Duration (* ms 1000000)))      ; SI: 1 ms = 10^6 ns
  (declare duration-seconds (U64 -> Duration))
  (define (duration-seconds s)   (%Duration (* s 1000000000)))    ; SI: 1 s  = 10^9 ns
  (declare duration-minutes (U64 -> Duration))
  (define (duration-minutes m)   (duration-seconds (* m +seconds-per-minute+)))
  (declare duration-as-millis (Duration -> U64))
  (define (duration-as-millis d) (int:quot (duration-as-nanos d) 1000000))
  (declare duration-add (Duration * Duration -> Duration))
  (define (duration-add a b)     (%Duration (+ (duration-as-nanos a) (duration-as-nanos b))))
  (declare duration-scale (Duration * U64 -> Duration))
  (define (duration-scale d k)   (%Duration (* (duration-as-nanos d) k)))
  (declare duration-min (Duration * Duration -> Duration))
  (define (duration-min a b)     (if (<= (duration-as-nanos a) (duration-as-nanos b)) a b))
  (declare duration-max (Duration * Duration -> Duration))
  (define (duration-max a b)     (if (>= (duration-as-nanos a) (duration-as-nanos b)) a b))

  ;; Rust Calendar `CronExpr` (`crates/effect/src/cron.rs`) -------------------

  (derive Eq)
  (define-type CronExpr (%CronExpr String))
  (declare cron-expr-raw (CronExpr -> String))
  (define (cron-expr-raw e) (match e ((%CronExpr raw) raw)))

  (declare cron-expr-make (String -> (Result RuntimeError CronExpr)))
  (define (cron-expr-make raw)
    (if (str-empty? raw)
        (Err (RtInvalidArg "cron expression must not be empty"))
        (Ok (%CronExpr raw))))

  (declare cron-next-utc (HasRuntime :r => CronExpr * I64 -> (Effect :r RuntimeError I64)))
  (define (cron-next-utc expr after-epoch-ms)
    "Compute next strictly-later UTC Unix epoch ms via Rust `crates/effect::Cron`."
    (do
      (rt-raw <- (asks-rt runtime-handle))
      (let raw-str = (cron-expr-raw expr))
      (next-ms <- (from-ffi-rt runtime-error-from-status rt-raw "cron-next-utc"
                    (fn () (lisp (-> (Result I32 I64)) (rt-raw raw-str after-epoch-ms)
                             (rt:ffi-result (rt:ffi-cron-next-utc rt-raw raw-str after-epoch-ms))))))
      (require (lisp (-> Boolean) (after-epoch-ms next-ms)
                 (cl:not (cl:null (mandrill-formal-kernels:cron-occurrence-monotonic-p
                                   after-epoch-ms next-ms))))
               (RtInternalDefect "cron-next-utc violated ACL2 cron-occurrence-monotonic-p (next <= after)"))
      (eff-succeed next-ms))))

;; Full Cron Policy Enums & ACL2 Domain 17 Validated Window Evaluators --------

(def-enum CronDayMatch (:prefix cron-day-match :code-type :u32
                        :json cl:nil :sql cl:nil :html cl:nil)
  (CronDayEither :either :code 0)
  (CronDayBoth   :both   :code 1))

(def-enum CronGapPolicy (:prefix cron-gap-policy :code-type :u32
                         :json cl:nil :sql cl:nil :html cl:nil)
  (CronGapSkip   :skip   :code 0)
  (CronGapReject :reject :code 1))

(def-enum CronOverlapPolicy (:prefix cron-overlap-policy :code-type :u32
                             :json cl:nil :sql cl:nil :html cl:nil)
  (CronOverlapEarlier :earlier :code 0)
  (CronOverlapLater   :later   :code 1)
  (CronOverlapBoth    :both    :code 2)
  (CronOverlapReject  :reject  :code 3))

(def-enum CronMissedPolicy (:prefix cron-missed-policy :code-type :u32
                            :json cl:nil :sql cl:nil :html cl:nil)
  (CronMissedSkip   :skip   :code 0)
  (CronMissedLatest :latest :code 1)
  (CronMissedAll    :all    :code 2))

(coalton-toplevel

  (declare %validate-cron-policy
           (CronDayMatch * I32 * CronGapPolicy * CronOverlapPolicy * CronMissedPolicy * UFix * UFix
            -> (Effect :r RuntimeError Unit)))
  (define (%validate-cron-policy day-match offset-secs gap-policy overlap-policy
                                 missed-policy max-days max-candidates)
    "Validate complete Cron policy fail-closed via ACL2 Domain 17 `validate-cron-policy-kernel`."
    (let ((day-kw (match day-match
                    ((CronDayEither) (lisp (-> RawVal) () :either))
                    ((CronDayBoth)   (lisp (-> RawVal) () :both))))
          (gap-kw (match gap-policy
                    ((CronGapSkip)   (lisp (-> RawVal) () :skip))
                    ((CronGapReject) (lisp (-> RawVal) () :error))))
          (ov-kw  (match overlap-policy
                    ((CronOverlapEarlier) (lisp (-> RawVal) () :first))
                    ((CronOverlapLater)   (lisp (-> RawVal) () :second))
                    ((CronOverlapBoth)    (lisp (-> RawVal) () :both))
                    ((CronOverlapReject)  (lisp (-> RawVal) () :error))))
          (ms-kw  (match missed-policy
                    ((CronMissedSkip)   (lisp (-> RawVal) () :skip))
                    ((CronMissedLatest) (lisp (-> RawVal) () :coalesce))
                    ((CronMissedAll)    (lisp (-> RawVal) () :catch-up)))))
      (eff-from-result
       (match (lisp (-> (Result String Unit))
                    (day-kw offset-secs gap-kw ov-kw ms-kw max-days max-candidates)
                (cl:cond
                  ((cl:not (mandrill-formal-kernels:cron-day-match-p day-kw))
                   (rt:make-result-err "cron policy rejected by ACL2 cron-day-match-p"))
                  ((cl:not (mandrill-formal-kernels:cron-offset-valid-p offset-secs))
                   (rt:make-result-err "cron policy rejected by ACL2 cron-offset-valid-p"))
                  (cl:t
                   (cl:let ((res (mandrill-formal-kernels:validate-cron-policy-kernel
                                  day-kw offset-secs gap-kw ov-kw ms-kw max-days max-candidates)))
                     (cl:if (cl:eq (cl:first res) :ok)
                            (rt:make-result-ok rt:*coalton-unit*)
                            (rt:make-result-err
                             (cl:format cl:nil "cron policy rejected by ACL2 kernel: ~S" (cl:second res))))))))
         ((Ok _)    (Ok Unit))
         ((Err msg) (Err (RtInvalidArg msg)))))))

  (declare cron-occurrences-between
           (HasRuntime :r => CronExpr * CronDayMatch * I32 * CronGapPolicy * CronOverlapPolicy *
            UFix * UFix * I64 * I64 -> (Effect :r RuntimeError String)))
  (define (cron-occurrences-between expr day-match offset-secs gap-policy overlap-policy
                                    max-days max-candidates after-ms through-ms)
    "Enumerate `CalendarOccurrence` JSON array in `(after-ms, through-ms]` via `effect::Cron`."
    (do
      (%validate-cron-policy day-match offset-secs gap-policy overlap-policy
                             CronMissedSkip max-days max-candidates)
      (rt-raw <- (asks-rt runtime-handle))
      (let raw-str = (cron-expr-raw expr))
      (let dm = (cron-day-match-code day-match))
      (let gp = (cron-gap-policy-code gap-policy))
      (let op = (cron-overlap-policy-code overlap-policy))
      (from-ffi-rt runtime-error-from-status rt-raw "cron-occurrences-between"
        (fn () (lisp (-> (Result I32 String))
                     (rt-raw raw-str dm offset-secs gp op max-days max-candidates after-ms through-ms)
                 (rt:ffi-result (ffi:effect-cron-occurrences-between
                                 rt-raw raw-str dm offset-secs gp op
                                 max-days max-candidates after-ms through-ms)))))))

  (declare cron-due
           (HasRuntime :r => CronExpr * CronDayMatch * I32 * CronGapPolicy * CronOverlapPolicy *
            CronMissedPolicy * UFix * UFix * I64 * I64 -> (Effect :r RuntimeError String)))
  (define (cron-due expr day-match offset-secs gap-policy overlap-policy missed-policy
                    max-days max-candidates after-ms now-ms)
    "Evaluate due/missed `CalendarOccurrence` JSON array in `(after-ms, now-ms]` via `effect::Cron::due`."
    (do
      (%validate-cron-policy day-match offset-secs gap-policy overlap-policy
                             missed-policy max-days max-candidates)
      (rt-raw <- (asks-rt runtime-handle))
      (let raw-str = (cron-expr-raw expr))
      (let dm = (cron-day-match-code day-match))
      (let gp = (cron-gap-policy-code gap-policy))
      (let op = (cron-overlap-policy-code overlap-policy))
      (let mp = (cron-missed-policy-code missed-policy))
      (from-ffi-rt runtime-error-from-status rt-raw "cron-due"
        (fn () (lisp (-> (Result I32 String))
                     (rt-raw raw-str dm offset-secs gp op mp max-days max-candidates after-ms now-ms)
                 (rt:ffi-result (ffi:effect-cron-due
                                 rt-raw raw-str dm offset-secs gp op mp
                                 max-days max-candidates after-ms now-ms)))))))

  (declare cron-eval-dst-window
           (HasRuntime :r => CronExpr * CronDayMatch * I32 * I32 * I64 *
            CronGapPolicy * CronOverlapPolicy * UFix * UFix * I64 * I64
            -> (Effect :r RuntimeError String)))
  (define (cron-eval-dst-window expr day-match before-offset-secs after-offset-secs
                                transition-utc-ms gap-policy overlap-policy
                                max-days max-candidates after-ms through-ms)
    "Evaluate `effect::Cron` across a synthetic DST transition zone exercising gap & overlap policies."
    (do
      (%validate-cron-policy day-match before-offset-secs gap-policy overlap-policy
                             CronMissedSkip max-days max-candidates)
      (%validate-cron-policy day-match after-offset-secs gap-policy overlap-policy
                             CronMissedSkip max-days max-candidates)
      (rt-raw <- (asks-rt runtime-handle))
      (let raw-str = (cron-expr-raw expr))
      (let dm = (cron-day-match-code day-match))
      (let gp = (cron-gap-policy-code gap-policy))
      (let op = (cron-overlap-policy-code overlap-policy))
      (from-ffi-rt runtime-error-from-status rt-raw "cron-eval-dst-window"
        (fn () (lisp (-> (Result I32 String))
                     (rt-raw raw-str dm before-offset-secs after-offset-secs transition-utc-ms
                      gp op max-days max-candidates after-ms through-ms)
                 (rt:ffi-result (ffi:effect-cron-eval-dst-window
                                 rt-raw raw-str dm before-offset-secs after-offset-secs
                                 transition-utc-ms gp op max-days max-candidates
                                 after-ms through-ms))))))))

;; `PreparedTokioClock` Timestamps, Wall-Clock UTC, Async Sleep, & Timeout ----

(def-ffi-effect clock-now-ns (-> :u64)
  :cap HasClock :handle clock-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "clock-now-ns"
  :lisp (rt:ffi-clock-now-ns rt-raw))

(def-ffi-effect clock-utc-ms (-> :i64)
  :cap HasClock :handle clock-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "clock-utc-ms"
  :lisp (rt:ffi-clock-utc-ms rt-raw))

(coalton-toplevel

  (declare clock-sleep (HasClock :r => Duration -> (Effect :r RuntimeError Unit)))
  (define (clock-sleep dur)
    "Cooperatively sleep for `dur` (nanosecond precision) via Rust `PreparedTokioClock` (`EventRing` `TimerFired`)."
    (let ((ns (duration-as-nanos dur)))
      (if (== ns 0)
          (eff-check-interrupt)
          (do
            (rt-raw <- (asks-rt clock-handle))
            (ev <- (await-runtime-op
                    (fn (_ op-id)
                      (lisp (-> I32) (rt-raw op-id ns)
                        (rt:ffi-submit-timer-ns rt-raw op-id ns)))))
            (let st = (.event-status ev))
            (if (== st 0)
                (eff-unit)
                (eff-fail (runtime-error-from-status st (runtime-last-error-detail rt-raw st "submit-timer-ns"))))))))

  (declare eff-timeout (HasClock :r => Duration * (Effect :r RuntimeError :a) -> (Effect :r RuntimeError (Optional :a))))
  (define (eff-timeout dur eff)
    "Race `eff` against `clock-sleep dur`; return `(Some val)` or `None` on timeout."
    (eff-map (fn (w) (match w ((Ok a) (Some a)) ((Err _) None)))
             (race-either eff (clock-sleep dur))))

  ;; Composable Stateful `Schedule :r :in :out` -------------------------------

  (derive Eq)
  (define-type (ScheduleDecision :out)
    (ScheduleContinue Duration :out)
    (ScheduleDone :out))

  (define-type (Schedule :r :in :out)
    (%Schedule (Effect :r RuntimeError (:in -> (Effect :r RuntimeError (ScheduleDecision :out))))))
  (define (%schedule-init s) (match s ((%Schedule init) init)))

  (declare %schedule-recurs (UFix -> (Schedule :r :in UFix)))
  (define (%schedule-recurs max-repeats)
    "Continue up to `max-repeats` times with zero delay, outputting the repetition count."
    (%Schedule
     (eff-map
      (fn (count-ref)
        (fn (_in)
          (do
            (n <- (ref-get count-ref))
            (if (< n max-repeats)
                (do
                  (ref-set count-ref (+ n 1))
                  (eff-succeed (ScheduleContinue (duration-zero) (+ n 1))))
                (eff-succeed (ScheduleDone n))))))
      (ref-make (the UFix 0)))))

  (declare %schedule-once (Void -> (Schedule :r :in UFix)))
  (define (%schedule-once) (%schedule-recurs 1))

  (declare %schedule-forever (Void -> (Schedule :r :in UFix)))
  (define (%schedule-forever)
    (%Schedule
     (eff-map
      (fn (count-ref)
        (fn (_in)
          (ref-modify count-ref (fn (n) (Tuple (ScheduleContinue (duration-zero) (+ n 1)) (+ n 1))))))
      (ref-make (the UFix 0)))))

  (declare %schedule-spaced (Duration -> (Schedule :r :in UFix)))
  (define (%schedule-spaced delay)
    (%Schedule
     (eff-map
      (fn (count-ref)
        (fn (_in)
          (ref-modify count-ref (fn (n) (Tuple (ScheduleContinue delay (+ n 1)) (+ n 1))))))
      (ref-make (the UFix 0)))))

  (declare %schedule-exponential (Duration * U64 -> (Schedule :r :in Duration)))
  (define (%schedule-exponential base-delay factor)
    (%Schedule
     (eff-map
      (fn (delay-ref)
        (fn (_in)
          (ref-modify delay-ref (fn (cur) (Tuple (ScheduleContinue cur cur) (duration-scale cur factor))))))
      (ref-make base-delay))))

  (declare %schedule-up-to (Duration * (Schedule :r :in :out) -> (Schedule :r :in :out)))
  (define (%schedule-up-to max-delay base)
    (%Schedule
     (eff-map
      (fn (step)
        (fn (inp)
          (eff-map (fn (dec)
                     (match dec
                       ((ScheduleContinue d out) (ScheduleContinue (duration-min d max-delay) out))
                       ((ScheduleDone out)       (ScheduleDone out))))
                   (step inp))))
      (%schedule-init base))))

  (declare %schedule-while-input ((:in -> Boolean) * (Schedule :r :in :out) -> (Schedule :r :in :out)))
  (define (%schedule-while-input pred base)
    (%Schedule
     (eff-map
      (fn (step)
        (fn (inp)
          (eff-map (fn (dec)
                     (match dec
                       ((ScheduleContinue d out) (if (pred inp) (ScheduleContinue d out) (ScheduleDone out)))
                       ((ScheduleDone out)       (ScheduleDone out))))
                   (step inp))))
      (%schedule-init base))))

  (define (%csprng-jitter-duration dur)
    "Apply unbiased Rust CSPRNG half-to-full decorrelated jitter within `[0.5 * dur, 1.0 * dur]` via `effect-random-range`."
    (let ((ns (duration-as-nanos dur)))
      (if (<= ns 1)
          (eff-succeed dur)
          (do
            (rt-raw <- (asks-rt random-handle))
            (let half = (int:quot ns 2))
            (let hi = (if (== ns (lisp (-> U64) () #xffffffffffffffff)) ns (+ ns 1)))
            (sampled <- (from-ffi-rt runtime-error-from-status rt-raw "random-range"
                          (fn () (lisp (-> (Result I32 U64)) (rt-raw half hi)
                                   (rt:ffi-result (rt:ffi-random-range rt-raw half hi))))))
            (eff-succeed (duration-nanos sampled))))))

  (declare %schedule-jittered (HasRandom :r => (Schedule :r :in :out) -> (Schedule :r :in :out)))
  (define (%schedule-jittered base)
    (%Schedule
     (eff-map
      (fn (step)
        (fn (inp)
          (do
            (dec <- (step inp))
            (match dec
              ((ScheduleContinue d out)
               (eff-map (fn (jd) (ScheduleContinue jd out)) (%csprng-jitter-duration d)))
              ((ScheduleDone out) (eff-succeed (ScheduleDone out)))))))
      (%schedule-init base))))

  (declare schedule-intersect ((Schedule :r :in :a) * (Schedule :r :in :b) -> (Schedule :r :in (Tuple :a :b))))
  (define (schedule-intersect s1 s2)
    "Continue only while BOTH `s1` and `s2` continue, sleeping the maximum of their delays."
    (%Schedule
     (do
       (step1 <- (%schedule-init s1))
       (step2 <- (%schedule-init s2))
       (eff-succeed
        (fn (inp)
          (do
            (d1 <- (step1 inp))
            (d2 <- (step2 inp))
            (eff-succeed
             (match (Tuple d1 d2)
               ((Tuple (ScheduleContinue t1 a) (ScheduleContinue t2 b))
                (ScheduleContinue (duration-max t1 t2) (Tuple a b)))
               ((Tuple (ScheduleContinue _ a) (ScheduleDone b)) (ScheduleDone (Tuple a b)))
               ((Tuple (ScheduleDone a) (ScheduleContinue _ b)) (ScheduleDone (Tuple a b)))
               ((Tuple (ScheduleDone a) (ScheduleDone b))       (ScheduleDone (Tuple a b)))))))))))

  (declare schedule-union ((Schedule :r :in :a) * (Schedule :r :in :b) -> (Schedule :r :in (Tuple :a :b))))
  (define (schedule-union s1 s2)
    "Continue while EITHER `s1` or `s2` continues, sleeping the minimum active delay."
    (%Schedule
     (do
       (step1 <- (%schedule-init s1))
       (step2 <- (%schedule-init s2))
       (eff-succeed
        (fn (inp)
          (do
            (d1 <- (step1 inp))
            (d2 <- (step2 inp))
            (eff-succeed
             (match (Tuple d1 d2)
               ((Tuple (ScheduleContinue t1 a) (ScheduleContinue t2 b))
                (ScheduleContinue (duration-min t1 t2) (Tuple a b)))
               ((Tuple (ScheduleContinue t1 a) (ScheduleDone b)) (ScheduleContinue t1 (Tuple a b)))
               ((Tuple (ScheduleDone a) (ScheduleContinue t2 b)) (ScheduleContinue t2 (Tuple a b)))
               ((Tuple (ScheduleDone a) (ScheduleDone b))        (ScheduleDone (Tuple a b)))))))))))

  (declare schedule-compose ((Schedule :r :in :mid) * (Schedule :r :mid :out) -> (Schedule :r :in :out)))
  (define (schedule-compose s1 s2)
    "Pipe the output of `s1` into `s2`, summing their delays when both continue."
    (%Schedule
     (do
       (step1 <- (%schedule-init s1))
       (step2 <- (%schedule-init s2))
       (eff-succeed
        (fn (inp)
          (do
            (d1 <- (step1 inp))
            (match d1
              ((ScheduleContinue t1 mid)
               (eff-map (fn (d2)
                          (match d2
                            ((ScheduleContinue t2 out) (ScheduleContinue (duration-add t1 t2) out))
                            ((ScheduleDone out)        (ScheduleDone out))))
                        (step2 mid)))
              ((ScheduleDone mid)
               (eff-map (fn (d2)
                          (match d2
                            ((ScheduleContinue _ out) (ScheduleDone out))
                            ((ScheduleDone out)       (ScheduleDone out))))
                        (step2 mid))))))))))

  ;; Retry & Repeat Execution Loops -------------------------------------------

  (define (%die-on-runtime-err eff)
    (eff-catch-all eff (fn (rt-err) (eff-die (runtime-error-message rt-err)))))

  (define (%sleep-for-schedule dur)
    (if (== (duration-as-nanos dur) 0)
        (eff-check-interrupt)
        (%die-on-runtime-err (clock-sleep dur))))

  (define (%retry-loop step-fn eff)
    (eff-catch-all
     eff
     (fn (err)
       (do
         (dec <- (%die-on-runtime-err (step-fn err)))
         (match dec
           ((ScheduleContinue delay _) (do (%sleep-for-schedule delay) (%retry-loop step-fn eff)))
           ((ScheduleDone _)           (eff-fail err)))))))

  (declare eff-retry (HasClock :r => (Schedule :r :e :out) * (Effect :r :e :a) -> (Effect :r :e :a)))
  (define (eff-retry sched eff)
    (do
      (step-fn <- (%die-on-runtime-err (%schedule-init sched)))
      (%retry-loop step-fn eff)))

  (define (%repeat-loop step-fn eff)
    (do
      (val <- eff)
      (dec <- (%die-on-runtime-err (step-fn val)))
      (match dec
        ((ScheduleContinue delay _) (do (%sleep-for-schedule delay) (%repeat-loop step-fn eff)))
        ((ScheduleDone out)         (eff-succeed out)))))

  (declare eff-repeat (HasClock :r => (Schedule :r :a :out) * (Effect :r :e :a) -> (Effect :r :e :out)))
  (define (eff-repeat sched eff)
    (do
      (step-fn <- (%die-on-runtime-err (%schedule-init sched)))
      (%repeat-loop step-fn eff))))
