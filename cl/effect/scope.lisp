;;;; cl/effect/scope.lisp
;;;;
;;;; Scoped resource acquisition (`Scope`, `with-scope`, `acquire-release`,
;;;; `acquire-release-exit`) with strict LIFO uninterruptible finalizers on all
;;;; 5 `Exit` channels.

(in-package #:effect)

(coalton-toplevel

  (define-type Scope (%Scope RawVal))
  (define (%scope-raw sc) (match sc ((%Scope raw) raw)))

  (define (%scope-create)
    (eff-sync (fn () (%Scope (lisp (-> RawVal) () (rt:make-scope-state))))))

  (declare scope-closed? (Scope -> (Effect :r :e Boolean)))
  (define (scope-closed? sc)
    (let ((raw (%scope-raw sc)))
      (eff-sync (fn () (lisp (-> Boolean) (raw) (rt:scope-closed-p raw))))))

  (declare scope-add-finalizer-exit (Scope * ((Exit RawVal RawVal) -> (Effect :r RawVal Unit)) -> (Effect :r :e Unit)))
  (define (scope-add-finalizer-exit sc fin)
    "Register an exit-aware finalizer on `sc`; if already closed, execute immediately and uninterruptibly."
    (eff-uninterruptible
     (let ((raw (%scope-raw sc)))
       (do
         (registered <- (eff-sync (fn () (lisp (-> Boolean) (raw fin)
                                           (rt:scope-add-finalizer raw fin)))))
         (if registered
             (eff-unit)
             (eff-fold-cause
              (fin (Succeeded (lisp (-> RawVal) () rt:*coalton-unit*)))
              (fn (ex)
                (match ex
                  ((Succeeded _) (eff-unit))
                  (_ (eff-die "Finalizer failed after scope already closed"))))))))))

  (declare scope-add-finalizer (Scope * (Effect :r :e-fin Unit) -> (Effect :r :e Unit)))
  (define (scope-add-finalizer sc fin)
    "Register an uninterruptible cleanup effect on `sc` (runs in LIFO order on close)."
    (scope-add-finalizer-exit sc (fn (_) (eff-map-error (fn (e) (lisp (-> RawVal) (e) e)) fin))))

  (define (%finalizer-exit-error fin-ex)
    (match fin-ex
      ((Succeeded _)            None)
      ((Failed e)               (Some (lisp (-> String) (e) (cl:format cl:nil "scope finalizer failed: ~A" e))))
      ((Defected msg)           (Some msg))
      ((Interrupted)            (Some "scope finalizer interrupted"))
      ((FinalizationFailed msg) (Some msg))))

  (define (%run-scope-finalizers fins exit-val first-err)
    "Run every registered finalizer in strict LIFO order so one failure never skips later cleanups."
    (match fins
      ((Nil)
       (match first-err
         ((None)     (eff-unit))
         ((Some msg) (eff-fail msg))))
      ((Cons fin rest)
       (eff-fold-cause
        (fin exit-val)
        (fn (fin-ex)
          (%run-scope-finalizers rest exit-val
                                 (match first-err
                                   ((Some _) first-err)
                                   ((None)   (%finalizer-exit-error fin-ex)))))))))

  (declare %close-scope (Scope * (Exit :e :a) -> (Effect :r String Unit)))
  (define (%close-scope sc primary-exit)
    (let ((raw (%scope-raw sc))
          (erased-exit (lisp (-> (Exit RawVal RawVal)) (primary-exit) primary-exit)))
      (do
        (fins <- (eff-sync
                  (fn ()
                    (lisp (-> (List ((Exit RawVal RawVal) -> (Effect :r RawVal Unit)))) (raw)
                      (rt:scope-take-finalizers raw)))))
        (%run-scope-finalizers fins erased-exit None))))

  (declare with-scope ((Scope -> (Effect :r :e :a)) -> (Effect :r :e :a)))
  (define (with-scope use)
    "Create a fresh `Scope`, execute `(use scope)`, and close uninterruptibly in LIFO order on every exit."
    (eff-uninterruptible
     (do
       (sc <- (%scope-create))
       (eff-on-exit (eff-interruptible (use sc)) (fn (ex) (%close-scope sc ex))))))

  (declare acquire-release-exit (Scope * (Effect :r :e :res) * (:res * (Exit RawVal RawVal) -> (Effect :r :e-fin Unit)) -> (Effect :r :e :res)))
  (define (acquire-release-exit sc acquire release)
    "Acquire `:res` uninterruptibly and register `(release res exit)` on `sc`."
    (eff-uninterruptible
     (do
       (res <- acquire)
       (scope-add-finalizer-exit
        sc
        (fn (ex) (eff-map-error (fn (e) (lisp (-> RawVal) (e) e)) (release res ex))))
       (eff-succeed res))))

  (declare acquire-release (Scope * (Effect :r :e :res) * (:res -> (Effect :r :e-fin Unit)) -> (Effect :r :e :res)))
  (define (acquire-release sc acquire release)
    "Acquire `:res` uninterruptibly and register `(release res)` on `sc`."
    (acquire-release-exit sc acquire (fn (res _) (release res)))))
