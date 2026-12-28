;;;; cl/effect/concurrency.lisp
;;;;
;;;; Structured cooperative concurrency primitives:
;;;; - Hierarchical `CancellationToken`, `fork`, `fork-in-scope`, `fiber-*`, `race`, `all-concurrent`
;;;; - `Ref`, `SynchronizedRef` (cooperative semaphore, zero mutex-across-await), `SubscriptionRef`
;;;; - `Deferred`, `Latch`, `Semaphore`, `PartitionedSemaphore`, `Queue`, `PubSub`, `Watch`, `Reactivity`
;;;; - Pull-based `Stream` & `Sink`

(in-package #:effect)

(coalton-toplevel

  (declare %raw-pair->optional (RawVal -> (Optional :a)))
  (define (%raw-pair->optional pair)
    (if (lisp (-> Boolean) (pair) (cl:car pair))
        (Some (lisp (-> :a) (pair) (cl:cdr pair)))
        None))

  ;; Cancellation Token Combinators -------------------------------------------

  (declare cancellation-new (Void -> (Effect :r :e CancellationToken)))
  (define (cancellation-new)
    (eff-sync (fn () (%wrap-cancel-token (lisp (-> RawVal) () (rt:make-cancellation-token))))))

  (declare cancellation-child (CancellationToken -> (Effect :r :e CancellationToken)))
  (define (cancellation-child parent)
    (let ((p (%cancel-token-raw parent)))
      (eff-sync (fn () (%wrap-cancel-token (lisp (-> RawVal) (p) (rt:cancellation-child p))))))))

(def-ffi-effect cancellation-cancel ((tok CancellationToken) -> Boolean)
  :sync t :let-binds ((raw (%cancel-token-raw tok))) :lisp (cl:not (cl:null (rt:cancellation-cancel raw))))
(def-ffi-effect cancellation-cancelled? ((tok CancellationToken) -> Boolean)
  :sync t :let-binds ((raw (%cancel-token-raw tok))) :lisp (cl:not (cl:null (rt:cancellation-cancelled-p raw))))

(coalton-toplevel

  ;; Fiber Fork, Join, Await, Poll, Interrupt ---------------------------------

  (declare fork ((Effect :r :e :a) -> (Effect :r :e2 (Fiber :e :a))))
  (define (fork eff)
    "Fork `eff` as a child cooperative fiber on the active `FiberScheduler` (or local runner)."
    (let ((wrap (the (RawVal -> (Fiber :e :a)) %wrap-fiber)))
      (do
        (env <- (eff-ask))
        (%Effect
         (lisp (-> RawVal) (eff env wrap)
           (rt:ast-with-fiber-ctx
            (cl:lambda (parent-fiber)
              (cl:let ((child (rt:current-or-local-fork parent-fiber eff env)))
                (rt:wrap-effect
                 (rt:ast-pure (coalton:call-coalton-function wrap child)))))))))))

  (declare fiber-id ((Fiber :e :a) -> FiberId))
  (define (fiber-id fib)
    (let ((raw (%fiber-raw fib)))
      (FiberId (lisp (-> U64) (raw) (rt:fiber-id raw)))))

  (declare fiber-status ((Fiber :e :a) -> (Effect :r :e2 FiberStatus)))
  (define (fiber-status fib)
    (let ((raw (%fiber-raw fib)))
      (eff-sync
       (fn ()
         (opt-or FiberDone (fiber-status-from-code (lisp (-> I32) (raw) (rt:fiber-status-code raw))))))))

  (declare fiber-poll ((Fiber :e :a) -> (Effect :r :e2 (Optional (Exit :e :a)))))
  (define (fiber-poll fib)
    (let ((raw (%fiber-raw fib)))
      (eff-sync (fn () (%raw-pair->optional (lisp (-> RawVal) (raw) (rt:fiber-result-if-done raw)))))))

  (declare fiber-await ((Fiber :e :a) -> (Effect :r :e2 (Exit :e :a))))
  (define (fiber-await fib)
    "Cooperatively suspend until `fib` completes and return its 5-channel `Exit :e :a`."
    (let ((raw (%fiber-raw fib)))
      (%Effect
       (lisp (-> RawVal) (raw)
         (rt:ast-suspend-wait
          (cl:lambda (resume-once parent-fiber)
            (cl:declare (cl:ignore parent-fiber))
            (cl:let ((wid (rt:fiber-register-waiter
                           raw
                           (cl:lambda (exit-val)
                             (cl:funcall resume-once :succeeded exit-val)))))
              (cl:lambda (outcome-kind)
                (cl:declare (cl:ignore outcome-kind))
                (rt:fiber-unregister-waiter raw wid)))))))))

  (declare fiber-join ((Fiber :e :a) -> (Effect :r :e :a)))
  (define (fiber-join fib) (eff-flat-map (fiber-await fib) eff-from-exit))

  (declare fiber-interrupt ((Fiber :e :a) -> (Effect :r :e2 (Exit :e :a))))
  (define (fiber-interrupt fib)
    "Cooperatively interrupt `fib`, wait for its uninterruptible finalizers, and return its `Exit`."
    (let ((raw (%fiber-raw fib)))
      (eff-uninterruptible
       (do
         (eff-sync (fn () (progn (lisp (-> RawVal) (raw) (rt:fiber-interrupt raw)) Unit)))
         (fiber-await fib)))))

  (declare interrupt ((Fiber :e :a) -> (Effect :r :e2 (Exit :e :a))))
  (define (interrupt fib) (fiber-interrupt fib))

  (declare fork-in-scope (Scope * (Effect :r :e :a) -> (Effect :r :e2 (Fiber :e :a))))
  (define (fork-in-scope sc eff)
    "Fork `eff` bound to `sc`: cooperatively interrupted when `sc` closes."
    (acquire-release sc (fork eff) (fn (fib) (eff-void (fiber-interrupt fib)))))

  ;; `Deferred :e :a` (One-Shot Asynchronous Promise) -------------------------

  (define-type (Deferred :e :a) (%Deferred RawVal))
  (define (%deferred-raw d) (match d ((%Deferred raw) raw)))

  (declare deferred-make (Void -> (Effect :r :e2 (Deferred :e :a))))
  (define (deferred-make)
    (eff-sync (fn () (%Deferred (lisp (-> RawVal) () (rt:make-deferred-state)))))))

(def-ffi-effect deferred-complete-exit ((d (Deferred :e :a)) (ex (Exit :e :a)) -> Boolean)
  :sync t :err :e2 :let-binds ((raw (%deferred-raw d))) :lisp (cl:not (cl:null (rt:deferred-complete raw ex))))
(def-ffi-effect deferred-done? ((d (Deferred :e :a)) -> Boolean)
  :sync t :err :e2 :let-binds ((raw (%deferred-raw d))) :lisp (cl:not (cl:null (rt:deferred-done-p raw))))

(coalton-toplevel

  (declare deferred-succeed ((Deferred :e :a) * :a -> (Effect :r :e2 Boolean)))
  (define (deferred-succeed d val) (deferred-complete-exit d (Succeeded val)))
  (declare deferred-fail ((Deferred :e :a) * :e -> (Effect :r :e2 Boolean)))
  (define (deferred-fail d err)    (deferred-complete-exit d (Failed err)))

  (declare deferred-poll ((Deferred :e :a) -> (Effect :r :e2 (Optional (Exit :e :a)))))
  (define (deferred-poll d)
    (let ((raw (%deferred-raw d)))
      (eff-sync (fn () (%raw-pair->optional (lisp (-> RawVal) (raw) (rt:deferred-poll raw)))))))

  (declare deferred-await ((Deferred :e :a) -> (Effect :r :e :a)))
  (define (deferred-await d)
    "Cooperatively suspend until `d` is completed, propagating its 5-channel `Exit`."
    (let ((raw (%deferred-raw d)))
      (do
        (ex-raw <-
          (%Effect
           (lisp (-> RawVal) (raw)
             (rt:ast-suspend-wait
              (cl:lambda (resume-once parent-fiber)
                (cl:declare (cl:ignore parent-fiber))
                (cl:let ((wid (rt:deferred-register-waiter
                               raw
                               (cl:lambda (exit-val)
                                 (cl:funcall resume-once :succeeded exit-val)))))
                  (cl:lambda (outcome-kind)
                    (cl:declare (cl:ignore outcome-kind))
                    (rt:deferred-unregister-waiter raw wid))))))))
        (eff-from-exit (lisp (-> (Exit :e :a)) (ex-raw) ex-raw)))))

  ;; Structured Concurrent Combinators ----------------------------------------

  (declare race-either ((Effect :r :e :a) * (Effect :r :e :b) -> (Effect :r :e (Result :b :a))))
  (define (race-either left right)
    "Race `left` vs `right` (`Ok a` if left wins, `Err b` if right wins), interrupting the loser."
    (with-scope
     (fn (sc)
       (do
         (winner  <- (deferred-make))
         (f-left  <- (fork-in-scope sc (do (ex <- (eff-exit left))  (eff-void (deferred-complete-exit winner (exit-map Ok ex))))))
         (f-right <- (fork-in-scope sc (do (ex <- (eff-exit right)) (eff-void (deferred-complete-exit winner (exit-map Err ex))))))
         (win-exit <- (eff-exit (deferred-await winner)))
         (eff-uninterruptible
          (do
            (fiber-interrupt f-left)
            (fiber-interrupt f-right)
            (eff-unit)))
         (eff-from-exit win-exit)))))

  (declare race ((Effect :r :e :a) * (Effect :r :e :a) -> (Effect :r :e :a)))
  (define (race left right)
    (eff-map (fn (r) (match r ((Ok a) a) ((Err b) b))) (race-either left right)))

  (declare all-concurrent ((List (Effect :r :e :a)) -> (Effect :r :e (List :a))))
  (define (all-concurrent effs)
    (with-scope
     (fn (sc)
       (do
         (fibs <- (eff-for-each effs (fn (e) (fork-in-scope sc e))))
         (eff-for-each fibs fiber-join)))))

  (declare for-each-concurrent ((List :a) * (:a -> (Effect :r :e :b)) -> (Effect :r :e (List :b))))
  (define (for-each-concurrent items f) (all-concurrent (map f items)))

  ;; `Ref :a` & `SynchronizedRef :a` ------------------------------------------

  (define-type (Ref :a) (%Ref RawVal))
  (define (%ref-raw r) (match r ((%Ref raw) raw)))

  (declare ref-make (:a -> (Effect :r :e (Ref :a))))
  (define (ref-make initial)
    (eff-sync (fn () (%Ref (lisp (-> RawVal) (initial) (rt:make-ref-state initial)))))))

(def-ffi-effect ref-get ((r (Ref :a)) -> :a)
  :sync t :let-binds ((raw (%ref-raw r))) :lisp (rt:ref-get raw))
(def-ffi-effect ref-set ((r (Ref :a)) (val :a) -> Unit)
  :sync t :let-binds ((raw (%ref-raw r))) :lisp (rt:ref-set raw val))
(def-ffi-effect ref-update ((r (Ref :a)) (f (:a -> :a)) -> Unit)
  :sync t :let-binds ((raw (%ref-raw r))) :lisp (rt:ref-update raw f))
(def-ffi-effect ref-modify ((r (Ref :a)) (f (:a -> (Tuple :b :a))) -> :b)
  :sync t
  :let-binds ((raw (%ref-raw r))
              (fst-fn (the ((Tuple :b :a) -> :b) fst))
              (snd-fn (the ((Tuple :b :a) -> :a) snd)))
  :lisp (rt:ref-modify raw f fst-fn snd-fn))

(coalton-toplevel

  (declare ref-inc! ((Ref I64) -> (Effect :r :e I64)))
  (define (ref-inc! r)
    "Atomically increment an `I64` `Ref` by 1 and return the new value."
    (ref-modify r (fn (x) (let ((nxt (+ x 1))) (Tuple nxt nxt)))))

  (define-type (SynchronizedRef :a) (%SyncRef RawVal))
  (define (%sync-ref-raw r) (match r ((%SyncRef raw) raw)))

  (declare sync-ref-make (:a -> (Effect :r :e (SynchronizedRef :a))))
  (define (sync-ref-make initial)
    (eff-sync (fn () (%SyncRef (lisp (-> RawVal) (initial) (rt:make-sync-ref-state initial))))))

  (declare %sync-ref-acquire ((SynchronizedRef :a) -> (Effect :r :e Unit)))
  (define (%sync-ref-acquire r)
    (let ((raw (%sync-ref-raw r)))
      (%Effect
       (lisp (-> RawVal) (raw)
         (rt:ast-suspend-wait
          (cl:lambda (resume-once parent-fiber)
            (cl:declare (cl:ignore parent-fiber))
            (rt:sync-ref-lock-acquire-wait raw resume-once))))))))

(def-ffi-effect sync-ref-get ((r (SynchronizedRef :a)) -> :a)
  :sync t :let-binds ((raw (%sync-ref-raw r))) :lisp (rt:sync-ref-get raw))
(def-ffi-effect %sync-ref-release ((r (SynchronizedRef :a)) -> Unit)
  :sync t :let-binds ((raw (%sync-ref-raw r))) :lisp (rt:sync-ref-lock-release raw))

(coalton-toplevel

  (declare sync-ref-modify-effect ((SynchronizedRef :a) * (:a -> (Effect :r :e (Tuple :b :a))) -> (Effect :r :e :b)))
  (define (sync-ref-modify-effect r f)
    "Run effectful `(f current)` exclusively under `r`'s cooperative permit and store the updated value."
    (let ((raw (%sync-ref-raw r)))
      (eff-bracket
       (%sync-ref-acquire r)
       (fn (_ _) (%sync-ref-release r))
       (fn (_)
         (do
           (cur  <- (sync-ref-get r))
           ((Tuple out next-val) <- (f cur))
           (eff-sync (fn () (progn (lisp (-> RawVal) (raw next-val) (rt:sync-ref-set raw next-val)) Unit)))
           (eff-succeed out))))))

  (declare sync-ref-update-effect ((SynchronizedRef :a) * (:a -> (Effect :r :e :a)) -> (Effect :r :e Unit)))
  (define (sync-ref-update-effect r f)
    (sync-ref-modify-effect r (fn (cur) (eff-map (fn (nxt) (Tuple Unit nxt)) (f cur)))))

  ;; `Latch` (Countdown Barrier) ----------------------------------------------

  (define-type Latch (%Latch RawVal))
  (define (%latch-raw l) (match l ((%Latch raw) raw)))

  (declare latch-make (UFix -> (Effect :r :e Latch)))
  (define (latch-make count)
    (eff-sync (fn () (%Latch (lisp (-> RawVal) (count) (rt:make-latch-state count))))))

  (declare latch-await (Latch -> (Effect :r :e Unit)))
  (define (latch-await l)
    (let ((raw (%latch-raw l)))
      (%Effect
       (lisp (-> RawVal) (raw)
         (rt:ast-suspend-wait
          (cl:lambda (resume-once parent-fiber)
            (cl:declare (cl:ignore parent-fiber))
            (cl:let ((wid (rt:latch-register-waiter
                           raw
                           (cl:lambda ()
                             (cl:funcall resume-once :succeeded rt:*coalton-unit*)))))
              (cl:lambda (outcome-kind)
                (cl:declare (cl:ignore outcome-kind))
                (rt:latch-unregister-waiter raw wid))))))))))

(def-ffi-effect latch-count-down ((l Latch) -> Unit)
  :sync t :let-binds ((raw (%latch-raw l))) :lisp (rt:latch-count-down raw))
(def-ffi-effect latch-open ((l Latch) -> Unit)
  :sync t :let-binds ((raw (%latch-raw l))) :lisp (rt:latch-open raw))
(def-ffi-effect latch-open? ((l Latch) -> Boolean)
  :sync t :let-binds ((raw (%latch-raw l))) :lisp (cl:not (cl:null (rt:latch-open-p raw))))

(coalton-toplevel

  ;; `Semaphore` & `PartitionedSemaphore :k` ----------------------------------

  (define-type Semaphore (%Semaphore RawVal))
  (define (%semaphore-raw s) (match s ((%Semaphore raw) raw)))

  (declare semaphore-make (UFix -> (Effect :r :e Semaphore)))
  (define (semaphore-make permits)
    (if (== permits 0)
        (eff-die "semaphore-make: permits must be >= 1")
        (eff-sync (fn () (%Semaphore (lisp (-> RawVal) (permits) (rt:make-semaphore-state permits)))))))

  (declare %semaphore-acquire (Semaphore * UFix -> (Effect :r :e Unit)))
  (define (%semaphore-acquire sem permits)
    (let ((raw (%semaphore-raw sem)))
      (%Effect
       (lisp (-> RawVal) (raw permits)
         (rt:ast-suspend-wait
          (cl:lambda (resume-once parent-fiber)
            (cl:declare (cl:ignore parent-fiber))
            (rt:semaphore-acquire-wait raw permits resume-once))))))))

(def-ffi-effect semaphore-available ((sem Semaphore) -> UFix)
  :sync t :let-binds ((raw (%semaphore-raw sem))) :lisp (rt:semaphore-available raw))
(def-ffi-effect %semaphore-release ((sem Semaphore) (permits UFix) -> Unit)
  :sync t :let-binds ((raw (%semaphore-raw sem))) :lisp (rt:semaphore-release raw permits))

(coalton-toplevel

  (declare semaphore-with-permits (Semaphore * UFix * (Effect :r :e :a) -> (Effect :r :e :a)))
  (define (semaphore-with-permits sem permits eff)
    "Acquire `permits`, execute `eff`, and guarantee uninterruptible release on every exit."
    (eff-bracket (%semaphore-acquire sem permits)
                 (fn (_ _) (%semaphore-release sem permits))
                 (fn (_) eff)))

  (define-type (PartitionedSemaphore :k) (%PartitionedSemaphore RawVal))
  (define (%psem-raw ps) (match ps ((%PartitionedSemaphore raw) raw)))

  (declare psem-make (UFix -> (Effect :r :e (PartitionedSemaphore :k))))
  (define (psem-make permits-per-key)
    (if (== permits-per-key 0)
        (eff-die "psem-make: permits-per-key must be >= 1")
        (eff-sync (fn () (%PartitionedSemaphore
                          (lisp (-> RawVal) (permits-per-key)
                            (rt:make-partitioned-semaphore-state permits-per-key)))))))

  (declare psem-with-permits (Into :k String => (PartitionedSemaphore :k) * :k * UFix * (Effect :r :e :a) -> (Effect :r :e :a)))
  (define (psem-with-permits ps key permits eff)
    (let ((raw (%psem-raw ps))
          (kstr (the String (into key))))
      (eff-bracket
       (%Effect
        (lisp (-> RawVal) (raw kstr permits)
          (rt:ast-suspend-wait
           (cl:lambda (resume-once parent-fiber)
             (cl:declare (cl:ignore parent-fiber))
             (rt:psem-acquire-wait raw kstr permits resume-once)))))
       (fn (_ _)
         (eff-sync (fn () (progn (lisp (-> RawVal) (raw kstr permits) (rt:psem-release raw kstr permits)) Unit))))
       (fn (_) eff))))

  ;; `Queue :a` & `PubSub :a` -------------------------------------------------

  (define-type (Queue :a) (%Queue RawVal))
  (define (%queue-raw q) (match q ((%Queue raw) raw)))

  (declare queue-bounded (UFix -> (Effect :r :e (Queue :a))))
  (define (queue-bounded capacity)
    (if (== capacity 0)
        (eff-die "queue-bounded: capacity must be >= 1")
        (eff-sync (fn () (%Queue (lisp (-> RawVal) (capacity) (rt:make-queue-state capacity)))))))

  (declare queue-try-take ((Queue :a) -> (Effect :r :e (Optional :a))))
  (define (queue-try-take q)
    (let ((raw (%queue-raw q)))
      (eff-sync (fn () (%raw-pair->optional (lisp (-> RawVal) (raw) (rt:queue-try-take raw)))))))

  (declare queue-offer ((Queue :a) * :a -> (Effect :r :e Boolean)))
  (define (queue-offer q item)
    (let ((raw (%queue-raw q)))
      (%Effect
       (lisp (-> RawVal) (raw item)
         (rt:ast-suspend-wait
          (cl:lambda (resume-once parent-fiber)
            (cl:declare (cl:ignore parent-fiber))
            (rt:queue-offer-wait raw item resume-once)))))))

  (declare queue-take ((Queue :a) -> (Effect :r :e (Optional :a))))
  (define (queue-take q)
    (let ((raw (%queue-raw q)))
      (eff-map
       %raw-pair->optional
       (%Effect
        (lisp (-> RawVal) (raw)
          (rt:ast-suspend-wait
           (cl:lambda (resume-once parent-fiber)
             (cl:declare (cl:ignore parent-fiber))
             (rt:queue-take-wait raw resume-once)))))))))

(def-ffi-effect queue-try-offer ((q (Queue :a)) (item :a) -> Boolean)
  :sync t :let-binds ((raw (%queue-raw q))) :lisp (cl:not (cl:null (rt:queue-try-offer raw item))))
(def-ffi-effect queue-size ((q (Queue :a)) -> UFix)
  :sync t :let-binds ((raw (%queue-raw q))) :lisp (rt:queue-size raw))
(def-ffi-effect queue-shutdown ((q (Queue :a)) -> Unit)
  :sync t :let-binds ((raw (%queue-raw q))) :lisp (rt:queue-shutdown raw))
(def-ffi-effect queue-shutdown? ((q (Queue :a)) -> Boolean)
  :sync t :let-binds ((raw (%queue-raw q))) :lisp (cl:not (cl:null (rt:queue-shutdown-p raw))))

(coalton-toplevel

  (define-type (PubSub :a) (%PubSub RawVal))
  (define (%pubsub-raw ps) (match ps ((%PubSub raw) raw)))

  (declare pubsub-bounded (UFix -> (Effect :r :e (PubSub :a))))
  (define (pubsub-bounded sub-capacity)
    (if (== sub-capacity 0)
        (eff-die "pubsub-bounded: sub-capacity must be >= 1")
        (eff-sync (fn () (%PubSub (lisp (-> RawVal) (sub-capacity) (rt:make-pubsub-state sub-capacity)))))))

  (declare pubsub-subscribe (Scope * (PubSub :a) -> (Effect :r :e (Queue :a))))
  (define (pubsub-subscribe sc ps)
    "Subscribe to `ps` within `sc`, auto-unsubscribing and shutting down the queue on scope exit."
    (let ((raw (%pubsub-raw ps)))
      (eff-map
       (fn (pair) (%Queue (lisp (-> RawVal) (pair) (cl:car pair))))
       (acquire-release
        sc
        (eff-sync (fn () (lisp (-> RawVal) (raw) (rt:pubsub-subscribe raw))))
        (fn (pair)
          (eff-sync (fn () (progn (lisp (-> RawVal) (pair) (cl:funcall (cl:cdr pair))) Unit)))))))))

(def-ffi-effect pubsub-publish ((ps (PubSub :a)) (item :a) -> UFix)
  :sync t :let-binds ((raw (%pubsub-raw ps))) :lisp (rt:pubsub-publish raw item))
(def-ffi-effect pubsub-shutdown ((ps (PubSub :a)) -> Unit)
  :sync t :let-binds ((raw (%pubsub-raw ps))) :lisp (rt:pubsub-shutdown raw))

(coalton-toplevel

  ;; `Watch :a`, `SubscriptionRef :a`, & `Reactivity` -------------------------

  (define-type (Watch :a) (%Watch RawVal))
  (define (%watch-raw w) (match w ((%Watch raw) raw)))

  (declare watch-make (:a -> (Effect :r :e (Watch :a))))
  (define (watch-make initial)
    (eff-sync (fn () (%Watch (lisp (-> RawVal) (initial) (rt:make-watch-state initial))))))

  (declare watch-changed ((Watch :a) * U64 -> (Effect :r :e (Tuple U64 :a))))
  (define (watch-changed w seen-version)
    (let ((raw (%watch-raw w)))
      (eff-map
       (fn (pair)
         (Tuple (lisp (-> U64) (pair) (cl:car pair))
                (lisp (-> :a)  (pair) (cl:cdr pair))))
       (%Effect
        (lisp (-> RawVal) (raw seen-version)
          (rt:ast-suspend-wait
           (cl:lambda (resume-once parent-fiber)
             (cl:declare (cl:ignore parent-fiber))
             (rt:watch-await-change raw seen-version resume-once)))))))))

(def-ffi-effect watch-get ((w (Watch :a)) -> :a)
  :sync t :let-binds ((raw (%watch-raw w))) :lisp (rt:watch-get raw))
(def-ffi-effect watch-version ((w (Watch :a)) -> U64)
  :sync t :let-binds ((raw (%watch-raw w))) :lisp (rt:watch-version raw))
(def-ffi-effect watch-set ((w (Watch :a)) (val :a) -> U64)
  :sync t :let-binds ((raw (%watch-raw w))) :lisp (rt:watch-set raw val))

(coalton-toplevel

  (define-type (SubscriptionRef :a) (%SubRef (Watch :a)))
  (define (%sub-ref-watch sr) (match sr ((%SubRef w) w)))

  (declare sub-ref-make (:a -> (Effect :r :e (SubscriptionRef :a))))
  (define (sub-ref-make initial)              (eff-map %SubRef (watch-make initial)))
  (declare sub-ref-get ((SubscriptionRef :a) -> (Effect :r :e :a)))
  (define (sub-ref-get sr)                    (watch-get (%sub-ref-watch sr)))
  (declare sub-ref-set ((SubscriptionRef :a) * :a -> (Effect :r :e U64)))
  (define (sub-ref-set sr val)                (watch-set (%sub-ref-watch sr) val))
  (declare sub-ref-version ((SubscriptionRef :a) -> (Effect :r :e U64)))
  (define (sub-ref-version sr)                (watch-version (%sub-ref-watch sr)))
  (declare sub-ref-await-change ((SubscriptionRef :a) * U64 -> (Effect :r :e (Tuple U64 :a))))
  (define (sub-ref-await-change sr seen-ver)  (watch-changed (%sub-ref-watch sr) seen-ver))
  (declare sub-ref-update ((SubscriptionRef :a) * (:a -> :a) -> (Effect :r :e U64)))
  (define (sub-ref-update sr f)
    (let ((w (%sub-ref-watch sr)))
      (do (cur <- (watch-get w)) (watch-set w (f cur)))))

  (define-type Reactivity (%Reactivity RawVal))
  (define (%reactivity-raw r) (match r ((%Reactivity raw) raw)))

  (declare reactivity-make (Void -> (Effect :r :e Reactivity)))
  (define (reactivity-make)
    (eff-sync (fn () (%Reactivity (lisp (-> RawVal) () (rt:make-reactivity-state))))))

  (declare reactivity-await-change (Reactivity * String * U64 -> (Effect :r :e U64)))
  (define (reactivity-await-change r key seen-version)
    (let ((raw (%reactivity-raw r)))
      (eff-map
       (fn (pair) (lisp (-> U64) (pair) (cl:car pair)))
       (%Effect
        (lisp (-> RawVal) (raw key seen-version)
          (rt:ast-suspend-wait
           (cl:lambda (resume-once parent-fiber)
             (cl:declare (cl:ignore parent-fiber))
             (rt:reactivity-await-change raw key seen-version resume-once)))))))))

(def-ffi-effect reactivity-version ((r Reactivity) (key String) -> U64)
  :sync t :let-binds ((raw (%reactivity-raw r))) :lisp (rt:reactivity-version raw key))
(def-ffi-effect reactivity-invalidate ((r Reactivity) (key String) -> U64)
  :sync t :let-binds ((raw (%reactivity-raw r))) :lisp (rt:reactivity-invalidate raw key))

(coalton-toplevel

  ;; Lazy Pull-Based Scoped `Stream :r :e :a` & `Sink :r :e :a :b` ------------

  (define-type (%StreamStep :r :e :a)
    %StreamEnd
    (%StreamEmit :a (Stream :r :e :a)))

  (define-type (Stream :r :e :a)
    (%Stream (Scope -> (Effect :r :e (%StreamStep :r :e :a)))))

  (declare %stream-pull-in (Scope * (Stream :r :e :a) -> (Effect :r :e (%StreamStep :r :e :a))))
  (define (%stream-pull-in sc st)
    (match st ((%Stream f) (f sc))))

  (declare %stream-make-child-scope (Scope -> (Effect :r :e Scope)))
  (define (%stream-make-child-scope parent-sc)
    "Create a child `Scope` linked to `parent-sc` so closing `parent-sc` closes the child too."
    (eff-uninterruptible
     (do
       (child-sc <- (%scope-create))
       (scope-add-finalizer-exit
        parent-sc
        (fn (ex)
          (eff-map-error (fn (e) (lisp (-> RawVal) (e) e))
                         (%close-scope child-sc ex))))
       (eff-succeed child-sc))))

  (declare %stream-close-child-ok (Scope -> (Effect :r String Unit)))
  (define (%stream-close-child-ok child-sc)
    (%close-scope child-sc (the (Exit Unit Unit) (Succeeded Unit))))

  (declare %stream-scoped-pull (Scope * (Stream :r :e :a) -> (Stream :r :e :a)))
  (define (%stream-scoped-pull child-sc st)
    (%Stream
     (fn (_)
       (do
         (step <- (%stream-pull-in child-sc st))
         (match step
           ((%StreamEnd)
            (eff-ensuring (eff-succeed %StreamEnd) (%stream-close-child-ok child-sc)))
           ((%StreamEmit a nxt)
            (eff-succeed (%StreamEmit a (%stream-scoped-pull child-sc nxt)))))))))

  (declare stream-empty (Void -> (Stream :r :e :a)))
  (define (stream-empty)     (%Stream (fn (_) (eff-succeed %StreamEnd))))
  (declare stream-succeed (:a -> (Stream :r :e :a)))
  (define (stream-succeed x) (%Stream (fn (_) (eff-succeed (%StreamEmit x (stream-empty))))))

  (declare stream-from-list ((List :a) -> (Stream :r :e :a)))
  (define (stream-from-list xs)
    (match xs
      ((Nil)      (stream-empty))
      ((Cons h t) (%Stream (fn (_) (eff-succeed (%StreamEmit h (stream-from-list t))))))))

  (declare stream-from-effect ((Effect :r :e :a) -> (Stream :r :e :a)))
  (define (stream-from-effect eff)
    (%Stream (fn (_) (eff-map (fn (a) (%StreamEmit a (stream-empty))) eff))))

  (declare stream-from-queue ((Queue :a) -> (Stream :r :e :a)))
  (define (stream-from-queue q)
    (%Stream
     (fn (_)
       (eff-map (fn (opt) (match opt ((None) %StreamEnd) ((Some item) (%StreamEmit item (stream-from-queue q)))))
                (queue-take q)))))

  (declare stream-bracket
           ((Effect :r :e :res)
            * (:res -> (Effect :r :e-fin Unit))
            * (:res -> (Stream :r :e :a))
            -> (Stream :r :e :a)))
  (define (stream-bracket acquire release use)
    "Acquire `:res` uninterruptibly in a child `Scope`, stream `(use res)`, and
     deterministically run `(release res)` once on EOF, `stream-take` early stop,
     typed failure, defect, or fiber interruption."
    (%Stream
     (fn (parent-sc)
       (eff-uninterruptible
        (do
          (child-sc <- (%stream-make-child-scope parent-sc))
          (res <- (acquire-release child-sc acquire release))
          (eff-interruptible
           (%stream-pull-in parent-sc (%stream-scoped-pull child-sc (use res)))))))))

  (declare stream-ensuring ((Stream :r :e :a) * (Effect :r :e-fin Unit) -> (Stream :r :e :a)))
  (define (stream-ensuring st finalizer)
    "Attach an uninterruptible `finalizer` to `st`, guaranteeing it runs once on
     EOF, early termination (`stream-take` / `sink-head`), error, defect, or interruption."
    (stream-bracket (eff-unit) (fn (_) finalizer) (fn (_) st)))

  (declare stream-map ((:a -> :b) * (Stream :r :e :a) -> (Stream :r :e :b)))
  (define (stream-map f st)
    (%Stream
     (fn (sc)
       (eff-map (fn (step)
                  (match step
                    ((%StreamEnd)        %StreamEnd)
                    ((%StreamEmit a nxt) (%StreamEmit (f a) (stream-map f nxt)))))
                (%stream-pull-in sc st)))))

  (declare stream-map-effect ((:a -> (Effect :r :e :b)) * (Stream :r :e :a) -> (Stream :r :e :b)))
  (define (stream-map-effect f st)
    (%Stream
     (fn (sc)
       (do
         (step <- (%stream-pull-in sc st))
         (match step
           ((%StreamEnd)        (eff-succeed %StreamEnd))
           ((%StreamEmit a nxt) (eff-map (fn (b) (%StreamEmit b (stream-map-effect f nxt))) (f a))))))))

  (define (%stream-filter-step sc pred st)
    (do
      (step <- (%stream-pull-in sc st))
      (match step
        ((%StreamEnd)        (eff-succeed %StreamEnd))
        ((%StreamEmit a nxt) (if (pred a)
                                 (eff-succeed (%StreamEmit a (stream-filter pred nxt)))
                                 (%stream-filter-step sc pred nxt))))))

  (declare stream-filter ((:a -> Boolean) * (Stream :r :e :a) -> (Stream :r :e :a)))
  (define (stream-filter pred st) (%Stream (fn (sc) (%stream-filter-step sc pred st))))

  (declare %stream-take-in (Scope * UFix * (Stream :r :e :a) -> (Stream :r :e :a)))
  (define (%stream-take-in child-sc n st)
    (%Stream
     (fn (_)
       (if (== n 0)
           (eff-ensuring (eff-succeed %StreamEnd) (%stream-close-child-ok child-sc))
           (do
             (step <- (%stream-pull-in child-sc st))
             (match step
               ((%StreamEnd)
                (eff-ensuring (eff-succeed %StreamEnd) (%stream-close-child-ok child-sc)))
               ((%StreamEmit a nxt)
                (if (== n 1)
                    (eff-ensuring (eff-succeed (%StreamEmit a (stream-empty)))
                                  (%stream-close-child-ok child-sc))
                    (eff-succeed (%StreamEmit a (%stream-take-in child-sc (- n 1) nxt)))))))))))

  (declare stream-take (UFix * (Stream :r :e :a) -> (Stream :r :e :a)))
  (define (stream-take n st)
    (if (== n 0)
        (stream-empty)
        (%Stream
         (fn (parent-sc)
           (do
             (child-sc <- (%stream-make-child-scope parent-sc))
             (%stream-pull-in parent-sc (%stream-take-in child-sc n st)))))))

  (define (%stream-drop-step sc n st)
    (if (== n (the UFix 0))
        (%stream-pull-in sc st)
        (do
          (step <- (%stream-pull-in sc st))
          (match step
            ((%StreamEnd)        (eff-succeed %StreamEnd))
            ((%StreamEmit _ nxt) (%stream-drop-step sc (- n 1) nxt))))))

  (declare stream-drop (UFix * (Stream :r :e :a) -> (Stream :r :e :a)))
  (define (stream-drop n st) (%Stream (fn (sc) (%stream-drop-step sc n st))))

  (declare stream-concat ((Stream :r :e :a) * (Stream :r :e :a) -> (Stream :r :e :a)))
  (define (stream-concat s1 s2)
    (%Stream
     (fn (sc)
       (do
         (step <- (%stream-pull-in sc s1))
         (match step
           ((%StreamEnd)        (%stream-pull-in sc s2))
           ((%StreamEmit a nxt) (eff-succeed (%StreamEmit a (stream-concat nxt s2)))))))))

  (declare stream-flat-map ((:a -> (Stream :r :e :b)) * (Stream :r :e :a) -> (Stream :r :e :b)))
  (define (stream-flat-map f st)
    (%Stream
     (fn (sc)
       (do
         (step <- (%stream-pull-in sc st))
         (match step
           ((%StreamEnd)        (eff-succeed %StreamEnd))
           ((%StreamEmit a nxt) (%stream-pull-in sc (stream-concat (f a) (stream-flat-map f nxt)))))))))

  (declare %stream-run-fold-in (Scope * (:b * :a -> :b) * :b * (Stream :r :e :a) -> (Effect :r :e :b)))
  (define (%stream-run-fold-in sc f acc st)
    (do
      (step <- (%stream-pull-in sc st))
      (match step
        ((%StreamEnd)        (eff-succeed acc))
        ((%StreamEmit a nxt) (%stream-run-fold-in sc f (f acc a) nxt)))))

  (declare stream-run-fold ((:b * :a -> :b) * :b * (Stream :r :e :a) -> (Effect :r :e :b)))
  (define (stream-run-fold f acc st)
    (with-scope (fn (sc) (%stream-run-fold-in sc f acc st))))

  (declare stream-run-collect ((Stream :r :e :a) -> (Effect :r :e (List :a))))
  (define (stream-run-collect st) (eff-map reverse (stream-run-fold (fn (acc x) (Cons x acc)) Nil st)))
  (declare stream-run-drain ((Stream :r :e :a) -> (Effect :r :e Unit)))
  (define (stream-run-drain st)   (stream-run-fold (fn (_ _) Unit) Unit st))

  (define-type (Sink :r :e :a :b) (%Sink ((Stream :r :e :a) -> (Effect :r :e :b))))
  (define (%sink-runner sk) (match sk ((%Sink f) f)))

  (declare stream-run-sink ((Stream :r :e :a) * (Sink :r :e :a :b) -> (Effect :r :e :b)))
  (define (stream-run-sink st sk) ((%sink-runner sk) st))
  (declare sink-collect-all (Void -> (Sink :r :e :a (List :a))))
  (define (sink-collect-all)      (%Sink stream-run-collect))
  (declare sink-drain (Void -> (Sink :r :e :a Unit)))
  (define (sink-drain)            (%Sink stream-run-drain))
  (declare sink-fold ((:b * :a -> :b) * :b -> (Sink :r :e :a :b)))
  (define (sink-fold f init)      (%Sink (fn (st) (stream-run-fold f init st))))
  (declare sink-count (Void -> (Sink :r :e :a UFix)))
  (define (sink-count)            (%Sink (fn (st) (stream-run-fold (fn (n _) (+ n 1)) (the UFix 0) st))))
  (declare sink-head (Void -> (Sink :r :e :a (Optional :a))))
  (define (sink-head)
    (%Sink
     (fn (st)
       (with-scope
        (fn (sc)
          (eff-map (fn (step) (match step ((%StreamEnd) None) ((%StreamEmit a _) (Some a))))
                   (%stream-pull-in sc st))))))))
