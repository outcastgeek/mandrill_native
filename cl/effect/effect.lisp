;;;; cl/effect/effect.lisp
;;;;
;;;; Lazy, stack-safe, cancellation-aware, resumable `Effect :r :e :a` backed by
;;;; the heap-stack iterative trampoline in `effect-internal`.

(in-package #:effect)

(coalton-toplevel

  ;; Core `Effect :r :e :a` & Trampoline Registration -------------------------

  (define-type (Effect :r :e :a) (%Effect RawVal))
  (define (%unwrap-effect e) (match e ((%Effect raw) raw)))
  (define (%wrap-effect raw) (%Effect raw))

  (define (%register-effect-runtime)
    (let ((unw (the ((Effect RawVal RawVal RawVal) -> RawVal) %unwrap-effect))
          (wrp (the (RawVal -> (Effect RawVal RawVal RawVal)) %wrap-effect))
          (u Unit))
      (progn
        (lisp (-> RawVal) (unw wrp u) (rt:register-effect-kit unw wrp u))
        Unit)))

  ;; Primitive Constructors ---------------------------------------------------

  (declare eff-succeed (:a -> (Effect :r :e :a)))
  (define (eff-succeed a)
    (%Effect (lisp (-> RawVal) (a) (rt:ast-pure a))))

  (declare eff-unit (Void -> (Effect :r :e Unit)))
  (define (eff-unit) (eff-succeed Unit))

  (declare eff-fail (:e -> (Effect :r :e :a)))
  (define (eff-fail e)
    (%Effect (lisp (-> RawVal) (e) (rt:ast-fail e))))

  (declare eff-die (String -> (Effect :r :e :a)))
  (define (eff-die msg)
    (%Effect (lisp (-> RawVal) (msg) (rt:ast-die msg))))

  (declare eff-die-with (DefectInfo -> (Effect :r :e :a)))
  (define (eff-die-with info)
    "Defect with structured `DefectInfo` (`UserDefect` or `LibraryDefectCode`)."
    (let ((msg (.defect-message info)))
      (%Effect (lisp (-> RawVal) (msg info) (rt:ast-die msg info)))))

  (declare eff-die-library (String * String -> (Effect :r :e :a)))
  (define (eff-die-library code msg)
    "Defect with a structured `LibraryDefectCode` preserving both `code` and `msg` losslessly."
    (eff-die-with (DefectInfo (LibraryDefectCode code) msg)))

  (declare eff-interrupt (Void -> (Effect :r :e :a)))
  (define (eff-interrupt)
    (%Effect (lisp (-> RawVal) () (rt:ast-interrupt))))

  (declare %eff-fin-failed (String -> (Effect :r :e :a)))
  (define (%eff-fin-failed msg)
    (%Effect (lisp (-> RawVal) (msg) (rt:ast-fin-failed msg))))

  (declare %eff-fin-failed-with (FinalizationInfo -> (Effect :r :e :a)))
  (define (%eff-fin-failed-with info)
    (let ((msg (finalization-format info)))
      (%Effect (lisp (-> RawVal) (msg info) (rt:ast-fin-failed msg info)))))

  (declare eff-sync ((Void -> :a) -> (Effect :r :e :a)))
  (define (eff-sync thunk)
    "Suspend a synchronous thunk; uncaught CL/Coalton errors become `Defected`."
    (%Effect (lisp (-> RawVal) (thunk) (rt:ast-sync thunk))))

  (declare eff-try-sync ((Void -> (Result :e :a)) -> (Effect :r :e :a)))
  (define (eff-try-sync thunk)
    "Run a synchronous thunk returning `(Result :e :a)`, mapping `Err` to `Failed`."
    (eff-flat-map (eff-sync thunk) eff-from-result))

  (declare eff-delay ((Void -> (Effect :r :e :a)) -> (Effect :r :e :a)))
  (define (eff-delay thunk)
    "Defer construction of an `Effect` until execution time."
    (eff-flat-map (eff-unit) (fn (_) (thunk))))

  (declare eff-ask (Void -> (Effect :r :e :r)))
  (define (eff-ask)
    (%Effect (lisp (-> RawVal) () (rt:ast-ask-env))))

  (declare eff-asks ((:r -> :a) -> (Effect :r :e :a)))
  (define (eff-asks f) (eff-map f (eff-ask)))

  (declare require (Boolean * :e -> (Effect :r :e Unit)))
  (define (require ok err)
    "Fail with `err` unless `ok` is `True`."
    (if ok (eff-unit) (eff-fail err)))

  (declare require-non-empty (String * :e -> (Effect :r :e Unit)))
  (define (require-non-empty text err)
    "Fail with `err` when `text` is empty."
    (require (non-empty? text) err))

  (declare runtime-last-error-detail (RawVal * I32 * String -> String))
  (define (runtime-last-error-detail rt-raw status context)
    "Enrich `context` with Rust's structured `MandrillErrorDetail` (`subsystem`, `message`) when available."
    (lisp (-> String) (rt-raw status context)
      (rt:ffi-enrich-error-context rt-raw status context)))

  (declare from-ffi ((I32 * String -> :e) * String * (Void -> (Result I32 :a)) -> (Effect :r :e :a)))
  (define (from-ffi map-status context thunk)
    "Run a synchronous FFI call returning `(Result I32 :a)`, mapping non-zero status via `map-status`."
    (eff-try-sync
     (fn ()
       (match (thunk)
         ((Ok val) (Ok val))
         ((Err st) (Err (map-status st context)))))))

  (declare from-ffi-rt ((I32 * String -> :e) * RawVal * String * (Void -> (Result I32 :a)) -> (Effect :r :e :a)))
  (define (from-ffi-rt map-status rt-raw context thunk)
    "Run a synchronous FFI call returning `(Result I32 :a)`, surfacing Rust `runtime-last-error` detail on error."
    (eff-try-sync
     (fn ()
       (match (thunk)
         ((Ok val) (Ok val))
         ((Err st) (Err (map-status st (runtime-last-error-detail rt-raw st context))))))))

  (declare from-ffi-rt-opt ((I32 * String -> :e) * RawVal * String * (Void -> (Result I32 :a)) -> (Effect :r :e (Optional :a))))
  (define (from-ffi-rt-opt map-status rt-raw context thunk)
    "Run a synchronous FFI call returning `(Result I32 :a)`, mapping `StatusNotFound` to `(Ok None)` and enriching other errors via `runtime-last-error`."
    (eff-try-sync
     (fn ()
       (match (thunk)
         ((Ok val) (Ok (Some val)))
         ((Err st)
          (if (== st (lisp (-> I32) () ffi:+mandrill-status-not-found+))
              (Ok None)
              (Err (map-status st (runtime-last-error-detail rt-raw st context)))))))))

  (declare eff-provide (:r * (Effect :r :e :a) -> (Effect :r2 :e :a)))
  (define (eff-provide env eff)
    (%Effect (lisp (-> RawVal) (env eff) (rt:ast-provide env eff))))

  (declare eff-check-interrupt (Void -> (Effect :r :e Unit)))
  (define (eff-check-interrupt)
    (%Effect (lisp (-> RawVal) () (rt:ast-check-interrupt))))

  (declare eff-uninterruptible ((Effect :r :e :a) -> (Effect :r :e :a)))
  (define (eff-uninterruptible eff)
    (%Effect (lisp (-> RawVal) (eff) (rt:ast-uninterruptible eff cl:t))))

  (declare eff-interruptible ((Effect :r :e :a) -> (Effect :r :e :a)))
  (define (eff-interruptible eff)
    (%Effect (lisp (-> RawVal) (eff) (rt:ast-uninterruptible eff cl:nil))))

  ;; Sequencing & Functor / Applicative / Monad Instances ---------------------

  (declare eff-flat-map ((Effect :r :e :a) * (:a -> (Effect :r :e :b)) -> (Effect :r :e :b)))
  (define (eff-flat-map eff k)
    (%Effect (lisp (-> RawVal) (eff k) (rt:ast-flat-map eff k))))

  (declare eff-map ((:a -> :b) * (Effect :r :e :a) -> (Effect :r :e :b)))
  (define (eff-map f eff)
    (eff-flat-map eff (fn (a) (eff-succeed (f a)))))

  (declare eff-zip-with ((:a * :b -> :c) * (Effect :r :e :a) * (Effect :r :e :b) -> (Effect :r :e :c)))
  (define (eff-zip-with f ea eb)
    (eff-flat-map ea (fn (a) (eff-map (fn (b) (f a b)) eb))))

  (declare eff-zip ((Effect :r :e :a) * (Effect :r :e :b) -> (Effect :r :e (Tuple :a :b))))
  (define (eff-zip ea eb) (eff-zip-with Tuple ea eb))

  (define-instance (Functor (Effect :r :e))
    (define (map f eff) (eff-map f eff)))

  (define-instance (Applicative (Effect :r :e))
    (define pure eff-succeed)
    (define liftA2 eff-zip-with))

  (define-instance (Monad (Effect :r :e))
    (define (>>= eff k) (eff-flat-map eff k)))

  ;; 5-Channel Error Handling, Finalization, & Async Suspension ---------------

  (declare eff-fold-cause ((Effect :r :e :a) * ((Exit :e :a) -> (Effect :r :e2 :b)) -> (Effect :r :e2 :b)))
  (define (eff-fold-cause eff on-exit)
    "Observe ALL 5 `Exit :e :a` channels of `eff` and continue with `on-exit`."
    (%Effect (lisp (-> RawVal) (eff on-exit) (rt:ast-fold-cause eff on-exit))))

  (declare eff-exit ((Effect :r :e :a) -> (Effect :r :e2 (Exit :e :a))))
  (define (eff-exit eff) (eff-fold-cause eff eff-succeed))

  (declare eff-from-exit ((Exit :e :a) -> (Effect :r :e :a)))
  (define (eff-from-exit ex)
    "Re-enter the trampoline from a materialized 5-channel `Exit`, preserving lossless defect/finalization metadata."
    (match ex
      ((Succeeded a)            (eff-succeed a))
      ((Failed e)               (eff-fail e))
      ((Defected msg)
       (match (exit-defect-info ex)
         ((Some info) (eff-die-with info))
         ((None)      (eff-die msg))))
      ((Interrupted)            (eff-interrupt))
      ((FinalizationFailed msg)
       (match (exit-finalization-info ex)
         ((Some info) (%eff-fin-failed-with info))
         ((None)      (%eff-fin-failed msg))))))

  (declare eff-from-result ((Result :e :a) -> (Effect :r :e :a)))
  (define (eff-from-result r)
    (match r
      ((Ok a)  (eff-succeed a))
      ((Err e) (eff-fail e))))

  (declare eff-from-optional ((Void -> :e) * (Optional :a) -> (Effect :r :e :a)))
  (define (eff-from-optional on-none opt)
    (match opt
      ((Some a) (eff-succeed a))
      ((None)   (eff-fail (on-none)))))

  (declare eff-map-error ((:e -> :e2) * (Effect :r :e :a) -> (Effect :r :e2 :a)))
  (define (eff-map-error f eff)
    (eff-fold-cause eff (fn (ex) (eff-from-exit (exit-map-error f ex)))))

  (declare eff-catch-all ((Effect :r :e :a) * (:e -> (Effect :r :e2 :a)) -> (Effect :r :e2 :a)))
  (define (eff-catch-all eff handler)
    "Recover from typed `Failed` errors; propagate defects, interruptions, and finalization failures losslessly."
    (eff-fold-cause
     eff
     (fn (ex)
       (match ex
         ((Succeeded a)            (eff-succeed a))
         ((Failed e)               (handler e))
         ((Defected msg)
          (match (exit-defect-info ex)
            ((Some info) (eff-die-with info))
            ((None)      (eff-die msg))))
         ((Interrupted)            (eff-interrupt))
         ((FinalizationFailed msg)
          (match (exit-finalization-info ex)
            ((Some info) (%eff-fin-failed-with info))
            ((None)      (%eff-fin-failed msg))))))))

  (declare eff-catch-some ((Effect :r :e :a) * (:e -> (Optional (Effect :r :e :a))) -> (Effect :r :e :a)))
  (define (eff-catch-some eff handler)
    (eff-catch-all eff (fn (e) (opt-or (eff-fail e) (handler e)))))

  (declare eff-or-else ((Effect :r :e :a) * (Void -> (Effect :r :e2 :a)) -> (Effect :r :e2 :a)))
  (define (eff-or-else primary fallback-thunk)
    (eff-catch-all primary (fn (_) (fallback-thunk))))

  (declare eff-fold ((Effect :r :e :a) * (:e -> :b) * (:a -> :b) -> (Effect :r :e2 :b)))
  (define (eff-fold eff on-fail on-ok)
    (eff-catch-all (eff-map on-ok eff) (fn (e) (eff-succeed (on-fail e)))))

  (declare eff-on-exit ((Effect :r :e :a) * ((Exit :e :a) -> (Effect :r :e-fin Unit)) -> (Effect :r :e :a)))
  (define (eff-on-exit eff finalizer)
    "Run `finalizer` uninterruptibly with `eff`'s 5-channel `Exit`; finalizer failure escalates to `FinalizationFailed`."
    (%Effect (lisp (-> RawVal) (eff finalizer) (rt:ast-ensuring eff finalizer))))

  (declare eff-ensuring ((Effect :r :e :a) * (Effect :r :e-fin Unit) -> (Effect :r :e :a)))
  (define (eff-ensuring eff cleanup) (eff-on-exit eff (fn (_) cleanup)))

  (declare eff-on-interrupt ((Effect :r :e :a) * (Effect :r :e-fin Unit) -> (Effect :r :e :a)))
  (define (eff-on-interrupt eff cleanup)
    (eff-on-exit eff (fn (ex) (match ex ((Interrupted) cleanup) (_ (eff-unit))))))

  (declare eff-bracket ((Effect :r :e :res) * (:res * (Exit :e :a) -> (Effect :r :e-fin Unit)) * (:res -> (Effect :r :e :a)) -> (Effect :r :e :a)))
  (define (eff-bracket acquire release use)
    "Acquire `:res` uninterruptibly, run `use` interruptibly, and release uninterruptibly."
    (eff-uninterruptible
     (do
       (res <- acquire)
       (eff-on-exit (eff-interruptible (use res)) (fn (ex) (release res ex))))))

  (declare eff-suspend-async ((:r * U64 -> I32) -> (Effect :r :e RawVal)))
  (define (eff-suspend-async submit-fn)
    "Submit an async Rust op and suspend until the matching `op-id` arrives on the regional `EventRing`."
    (%Effect
     (lisp (-> RawVal) (submit-fn)
       (rt:ast-suspend-op
        (cl:lambda (env op-id)
          (coalton:call-coalton-function submit-fn env op-id))))))

  ;; Combinators & Synchronous Execution --------------------------------------

  (declare eff-tap ((:a -> (Effect :r :e :b)) * (Effect :r :e :a) -> (Effect :r :e :a)))
  (define (eff-tap f eff)       (do (a <- eff) (f a) (eff-succeed a)))
  (declare eff-tap-error ((:e -> (Effect :r :e :b)) * (Effect :r :e :a) -> (Effect :r :e :a)))
  (define (eff-tap-error f eff) (eff-catch-all eff (fn (e) (do (f e) (eff-fail e)))))

  (define (%eff-for-each-loop items f acc)
    (match items
      ((Nil) (eff-succeed (reverse acc)))
      ((Cons head rest)
       (do
         (v <- (f head))
         (%eff-for-each-loop rest f (Cons v acc))))))

  (declare eff-for-each ((List :a) * (:a -> (Effect :r :e :b)) -> (Effect :r :e (List :b))))
  (define (eff-for-each items f) (%eff-for-each-loop items f Nil))
  (declare eff-all ((List (Effect :r :e :a)) -> (Effect :r :e (List :a))))
  (define (eff-all effs)         (eff-for-each effs id))
  (declare eff-when (Boolean * (Effect :r :e Unit) -> (Effect :r :e Unit)))
  (define (eff-when cond eff)    (if cond eff (eff-unit)))
  (declare eff-unless (Boolean * (Effect :r :e Unit) -> (Effect :r :e Unit)))
  (define (eff-unless cond eff)  (if cond (eff-unit) eff))
  (declare eff-void ((Effect :r :e :a) -> (Effect :r :e Unit)))
  (define (eff-void eff)         (eff-map (fn (_) Unit) eff))
  (declare eff-ignore ((Effect :r :e :a) -> (Effect :r :e2 Unit)))
  (define (eff-ignore eff)       (eff-catch-all (eff-void eff) (fn (_) (eff-unit))))

  ;; Uniform Error-to-String Normalization (`HasErrorMessage`) ----------------

  (define-class (HasErrorMessage :e)
    "Uniform human-readable error message projection across all Effect subsystems & domain errors."
    (error-message (:e -> String)))

  (define-instance (HasErrorMessage String)
    (define (error-message s) s))

  (declare err->string (HasErrorMessage :e => (Effect :r :e :a) -> (Effect :r String :a)))
  (define (err->string eff)
    "Normalize any `HasErrorMessage` error channel into `String`."
    (eff-map-error error-message eff))

  (declare result-err->string (HasErrorMessage :e => (Result :e :a) -> (Effect :r String :a)))
  (define (result-err->string res)
    "Lift a pure `(Result :e :a)` into `(Effect :r String :a)` via `HasErrorMessage`."
    (match res
      ((Ok v)  (eff-succeed v))
      ((Err e) (eff-fail (error-message e)))))

  (declare run-effect-sync ((Effect :r :e :a) * :r -> (Exit :e :a)))
  (define (run-effect-sync eff env)
    (lisp (-> (Exit :e :a)) (eff env) (rt:run-effect-sync eff env)))

  (declare run-effect-sync-cancellable ((Effect :r :e :a) * :r * RawVal -> (Exit :e :a)))
  (define (run-effect-sync-cancellable eff env cancel-raw)
    (lisp (-> (Exit :e :a)) (eff env cancel-raw)
      (rt:run-effect-sync-cancellable eff env cancel-raw))))

(cl:eval-when (:load-toplevel :execute)
  (coalton (%register-effect-runtime)))
