;;;; cl/effect/sync-primitives.lisp
;;;;
;;;; Thread-safe & cancellation-safe Ref, SyncRef, Deferred, Latch, Semaphore,
;;;; PartitionedSemaphore, Queue, PubSub, Watch, and Reactivity primitives.

(in-package #:effect-internal)

;;; ---------------------------------------------------------------------------
;;; 8. Concurrency Primitives (Thread-Safe & Cancellation-Safe)
;;; ---------------------------------------------------------------------------

;; --- Ref ---
(defstruct (ref-state (:constructor %make-ref-state (value)))
  (lock (bt:make-lock "effect-ref") :read-only t)
  value)

(defun make-ref-state (initial)
  (%make-ref-state initial))

(defun ref-get (ref)
  (bt:with-lock-held ((ref-state-lock ref))
    (ref-state-value ref)))

(defun ref-set (ref val)
  (bt:with-lock-held ((ref-state-lock ref))
    (setf (ref-state-value ref) val))
  *coalton-unit*)

(defun ref-update (ref fn)
  (bt:with-lock-held ((ref-state-lock ref))
    (setf (ref-state-value ref)
          (coalton:call-coalton-function fn (ref-state-value ref))))
  *coalton-unit*)

(defun ref-modify (ref fn fst-fn snd-fn)
  "Atomically apply `fn` returning `(Tuple result next-state)` -> return `result`."
  (bt:with-lock-held ((ref-state-lock ref))
    (let* ((pair (coalton:call-coalton-function fn (ref-state-value ref)))
           (res (coalton:call-coalton-function fst-fn pair))
           (next (coalton:call-coalton-function snd-fn pair)))
      (setf (ref-state-value ref) next)
      res)))

;; --- Deferred ---
(defstruct (deferred-state (:constructor make-deferred-state ()))
  (lock (bt:make-lock "effect-deferred") :read-only t)
  (completed-p nil :type boolean)
  (exit-val nil)
  (waiters nil :type list)
  (next-id 1 :type (integer 1 *)))

(defun deferred-done-p (def)
  (bt:with-lock-held ((deferred-state-lock def))
    (deferred-state-completed-p def)))

(defun deferred-poll (def)
  (bt:with-lock-held ((deferred-state-lock def))
    (if (deferred-state-completed-p def)
        (cons t (deferred-state-exit-val def))
        (cons nil nil))))

(defun deferred-complete (def exit-val)
  "Complete `def` with Coalton `Exit` once. Returns T if this call completed it, NIL if already done."
  (let ((won nil)
        (waiters nil))
    (bt:with-lock-held ((deferred-state-lock def))
      (unless (deferred-state-completed-p def)
        (setf (deferred-state-completed-p def) t
              (deferred-state-exit-val def) exit-val
              won t
              waiters (nreverse (deferred-state-waiters def))
              (deferred-state-waiters def) nil)))
    (when won
      (dolist (entry waiters)
        (ignore-errors (funcall (cdr entry) exit-val))))
    won))

(defun deferred-register-waiter (def fn)
  (let ((done-p nil)
        (ex nil)
        (id nil))
    (bt:with-lock-held ((deferred-state-lock def))
      (if (deferred-state-completed-p def)
          (setf done-p t
                ex (deferred-state-exit-val def))
          (progn
            (setf id (deferred-state-next-id def))
            (incf (deferred-state-next-id def))
            (push (cons id fn) (deferred-state-waiters def)))))
    (when done-p
      (funcall fn ex))
    id))

(defun deferred-unregister-waiter (def id)
  (when id
    (bt:with-lock-held ((deferred-state-lock def))
      (setf (deferred-state-waiters def)
            (delete id (deferred-state-waiters def) :key #'car :test #'eql))))
  nil)

;; --- Latch ---
(defstruct (latch-state (:constructor %make-latch-state (count)))
  (lock (bt:make-lock "effect-latch") :read-only t)
  (count 0 :type (integer 0 *))
  (waiters nil :type list)
  (next-id 1 :type (integer 1 *)))

(defun make-latch-state (count)
  (unless (and (integerp count) (>= count 0))
    (error "latch count must be >= 0, got ~S" count))
  (%make-latch-state count))

(defun latch-open-p (latch)
  (bt:with-lock-held ((latch-state-lock latch))
    (zerop (latch-state-count latch))))

(defun latch-count-down (latch)
  (let ((waiters nil))
    (bt:with-lock-held ((latch-state-lock latch))
      (when (> (latch-state-count latch) 0)
        (decf (latch-state-count latch))
        (when (zerop (latch-state-count latch))
          (setf waiters (nreverse (latch-state-waiters latch))
                (latch-state-waiters latch) nil))))
    (dolist (entry waiters)
      (ignore-errors (funcall (cdr entry))))
    *coalton-unit*))

(defun latch-open (latch)
  (let ((waiters nil))
    (bt:with-lock-held ((latch-state-lock latch))
      (when (> (latch-state-count latch) 0)
        (setf (latch-state-count latch) 0
              waiters (nreverse (latch-state-waiters latch))
              (latch-state-waiters latch) nil)))
    (dolist (entry waiters)
      (ignore-errors (funcall (cdr entry))))
    *coalton-unit*))

(defun latch-register-waiter (latch fn)
  (let ((open-p nil)
        (id nil))
    (bt:with-lock-held ((latch-state-lock latch))
      (if (zerop (latch-state-count latch))
          (setf open-p t)
          (progn
            (setf id (latch-state-next-id latch))
            (incf (latch-state-next-id latch))
            (push (cons id fn) (latch-state-waiters latch)))))
    (when open-p
      (funcall fn))
    id))

(defun latch-unregister-waiter (latch id)
  (when id
    (bt:with-lock-held ((latch-state-lock latch))
      (setf (latch-state-waiters latch)
            (delete id (latch-state-waiters latch) :key #'car :test #'eql))))
  nil)

;; --- Semaphore (Fair FIFO, Cancellation-Safe Zero-Leak Permits) ---
(defstruct sem-waiter
  (id 1 :type (integer 1 *))
  (permits 1 :type (integer 1 *))
  resume-once)

(defstruct (semaphore-state (:constructor %make-semaphore-state (available)))
  (lock (bt:make-lock "effect-sem") :read-only t)
  (available 0 :type (integer 0 *))
  (waiters nil :type list)
  (next-id 1 :type (integer 1 *)))

(defun make-semaphore-state (permits)
  (unless (and (integerp permits) (>= permits 1))
    (error "semaphore permits must be >= 1, got ~S" permits))
  (%make-semaphore-state permits))

(defun semaphore-available (sem)
  (bt:with-lock-held ((semaphore-state-lock sem))
    (semaphore-state-available sem)))

(defun %semaphore-drain-locked (sem)
  "Pop as many head FIFO waiters as `available` satisfies; return list of `(resume-once . permits)`."
  (let ((to-wake nil))
    (loop while (and (semaphore-state-waiters sem)
                     (>= (semaphore-state-available sem)
                         (sem-waiter-permits (car (semaphore-state-waiters sem)))))
          do (let ((w (pop (semaphore-state-waiters sem))))
               (decf (semaphore-state-available sem) (sem-waiter-permits w))
               (push (cons (sem-waiter-resume-once w) (sem-waiter-permits w)) to-wake)))
    (nreverse to-wake)))

(defun semaphore-release (sem permits)
  (when (> permits 0)
    (let ((to-wake nil))
      (bt:with-lock-held ((semaphore-state-lock sem))
        (incf (semaphore-state-available sem) permits)
        (setf to-wake (%semaphore-drain-locked sem)))
      (dolist (entry to-wake)
        (unless (funcall (car entry) :succeeded *coalton-unit*)
          ;; Waiter was cancelled right as permit was granted -> refund immediately (ZERO leak!)
          (semaphore-release sem (cdr entry))))))
  *coalton-unit*)

(defun semaphore-acquire-wait (sem permits resume-once)
  "Attempt FIFO acquisition of `permits`; returns cleanup hook `(lambda (outcome-kind) ...)`."
  (unless (and (integerp permits) (>= permits 1))
    (funcall resume-once :defected (format nil "semaphore acquire permits must be >= 1, got ~S" permits))
    (return-from semaphore-acquire-wait nil))
  (let ((acquired-now nil)
        (waiter-id nil))
    (bt:with-lock-held ((semaphore-state-lock sem))
      (if (and (null (semaphore-state-waiters sem))
               (>= (semaphore-state-available sem) permits))
          (progn
            (decf (semaphore-state-available sem) permits)
            (setf acquired-now t))
          (progn
            (setf waiter-id (semaphore-state-next-id sem))
            (incf (semaphore-state-next-id sem))
            (setf (semaphore-state-waiters sem)
                  (nconc (semaphore-state-waiters sem)
                         (list (make-sem-waiter :id waiter-id
                                                :permits permits
                                                :resume-once resume-once)))))))
    (if acquired-now
        (progn
          (unless (funcall resume-once :succeeded *coalton-unit*)
            (semaphore-release sem permits))
          nil)
        (lambda (outcome-kind)
          (when (eq outcome-kind :interrupted)
            (let ((to-wake nil))
              (bt:with-lock-held ((semaphore-state-lock sem))
                (setf (semaphore-state-waiters sem)
                      (delete waiter-id (semaphore-state-waiters sem)
                              :key #'sem-waiter-id :test #'eql))
                ;; Removing a head waiter might unblock smaller queued waiters!
                (setf to-wake (%semaphore-drain-locked sem)))
              (dolist (entry to-wake)
                (unless (funcall (car entry) :succeeded *coalton-unit*)
                  (semaphore-release sem (cdr entry))))))))))

;; --- SynchronizedRef (Uses 1-permit Semaphore — NEVER holds OS mutex across Effect suspension!) ---
(defstruct (sync-ref-state (:constructor %make-sync-ref-state (ref sem)))
  (ref nil :read-only t)
  (sem nil :read-only t))

(defun make-sync-ref-state (initial)
  (%make-sync-ref-state (make-ref-state initial) (make-semaphore-state 1)))

(defun sync-ref-get (sref)
  (ref-get (sync-ref-state-ref sref)))

(defun sync-ref-set (sref val)
  (ref-set (sync-ref-state-ref sref) val))

(defun sync-ref-lock-acquire-wait (sref resume-once)
  (semaphore-acquire-wait (sync-ref-state-sem sref) 1 resume-once))

(defun sync-ref-lock-release (sref)
  (semaphore-release (sync-ref-state-sem sref) 1))

;; --- PartitionedSemaphore ---
(defstruct (partitioned-semaphore-state (:constructor %make-psem-state (permits-per-key)))
  (lock (bt:make-lock "effect-psem") :read-only t)
  (permits-per-key 1 :type (integer 1 *) :read-only t)
  (table (make-hash-table :test 'equal) :read-only t))

(defun make-partitioned-semaphore-state (permits-per-key)
  (unless (and (integerp permits-per-key) (>= permits-per-key 1))
    (error "partitioned semaphore permits-per-key must be >= 1, got ~S" permits-per-key))
  (%make-psem-state permits-per-key))

(defun %psem-get-or-create (psem key)
  (bt:with-lock-held ((partitioned-semaphore-state-lock psem))
    (or (gethash key (partitioned-semaphore-state-table psem))
        (setf (gethash key (partitioned-semaphore-state-table psem))
              (make-semaphore-state (partitioned-semaphore-state-permits-per-key psem))))))

(defun psem-acquire-wait (psem key permits resume-once)
  (semaphore-acquire-wait (%psem-get-or-create psem key) permits resume-once))

(defun psem-release (psem key permits)
  (semaphore-release (%psem-get-or-create psem key) permits))

;; --- Bounded Queue (Backpressure on Offer & Take, Cancellation-Safe) ---
(defstruct q-offer-waiter id item resume-once)
(defstruct q-take-waiter id resume-once)

(defstruct (queue-state (:constructor %make-queue-state (capacity)))
  (lock (bt:make-lock "effect-queue") :read-only t)
  (capacity 1 :type (integer 1 *) :read-only t)
  (items-head nil :type list)
  (items-tail nil :type list)
  (count 0 :type (integer 0 *))
  (offer-waiters nil :type list)
  (take-waiters nil :type list)
  (shutdown-p nil :type boolean)
  (next-id 1 :type (integer 1 *)))

(defun make-queue-state (capacity)
  (unless (and (integerp capacity) (>= capacity 1))
    (error "queue capacity must be >= 1, got ~S" capacity))
  (%make-queue-state capacity))

(defun %q-push-item-locked (q item)
  (let ((cell (cons item nil)))
    (if (null (queue-state-items-head q))
        (setf (queue-state-items-head q) cell
              (queue-state-items-tail q) cell)
        (progn
          (setf (cdr (queue-state-items-tail q)) cell
                (queue-state-items-tail q) cell)))
    (incf (queue-state-count q))))

(defun %q-pop-item-locked (q)
  (let ((item (car (queue-state-items-head q))))
    (setf (queue-state-items-head q) (cdr (queue-state-items-head q)))
    (when (null (queue-state-items-head q))
      (setf (queue-state-items-tail q) nil))
    (decf (queue-state-count q))
    item))

(defun queue-size (q)
  (bt:with-lock-held ((queue-state-lock q))
    (queue-state-count q)))

(defun queue-shutdown-p (q)
  (bt:with-lock-held ((queue-state-lock q))
    (queue-state-shutdown-p q)))

(defun queue-try-offer (q item)
  "Non-blocking offer. Returns T if accepted, NIL if full or shutdown."
  (let ((taker nil)
        (accepted nil))
    (bt:with-lock-held ((queue-state-lock q))
      (unless (queue-state-shutdown-p q)
        (cond
          ((queue-state-take-waiters q)
           (setf taker (pop (queue-state-take-waiters q))
                 accepted t))
          ((< (queue-state-count q) (queue-state-capacity q))
           (%q-push-item-locked q item)
           (setf accepted t)))))
    (when taker
      (unless (funcall (q-take-waiter-resume-once taker) :succeeded (cons t item))
        ;; Taker was cancelled right before handoff -> re-offer cleanly!
        (queue-try-offer q item)))
    accepted))

(defun queue-try-take (q)
  "Non-blocking take. Returns `(cons t item)` if available, `(cons nil nil)` if empty."
  (let ((found nil)
        (item nil)
        (offerer nil))
    (bt:with-lock-held ((queue-state-lock q))
      (when (> (queue-state-count q) 0)
        (setf item (%q-pop-item-locked q)
              found t)
        (when (and (not (queue-state-shutdown-p q))
                   (queue-state-offer-waiters q))
          (setf offerer (pop (queue-state-offer-waiters q)))
          (%q-push-item-locked q (q-offer-waiter-item offerer)))))
    (when offerer
      (funcall (q-offer-waiter-resume-once offerer) :succeeded t))
    (if found (cons t item) (cons nil nil))))

(defun queue-offer-wait (q item resume-once)
  "Suspendable offer delivering `Boolean` (T=accepted, NIL=shutdown) via `resume-once`."
  (let ((immediate nil)
        (immediate-val nil)
        (taker nil)
        (waiter-id nil))
    (bt:with-lock-held ((queue-state-lock q))
      (cond
        ((queue-state-shutdown-p q)
         (setf immediate t immediate-val nil))
        ((queue-state-take-waiters q)
         (setf taker (pop (queue-state-take-waiters q))
               immediate t immediate-val t))
        ((< (queue-state-count q) (queue-state-capacity q))
         (%q-push-item-locked q item)
         (setf immediate t immediate-val t))
        (t
         (setf waiter-id (queue-state-next-id q))
         (incf (queue-state-next-id q))
         (setf (queue-state-offer-waiters q)
               (nconc (queue-state-offer-waiters q)
                      (list (make-q-offer-waiter :id waiter-id
                                                 :item item
                                                 :resume-once resume-once)))))))
    (when taker
      (unless (funcall (q-take-waiter-resume-once taker) :succeeded (cons t item))
        (queue-try-offer q item)))
    (if immediate
        (progn
          (funcall resume-once :succeeded immediate-val)
          nil)
        (lambda (outcome-kind)
          (when (eq outcome-kind :interrupted)
            (bt:with-lock-held ((queue-state-lock q))
              (setf (queue-state-offer-waiters q)
                    (delete waiter-id (queue-state-offer-waiters q)
                            :key #'q-offer-waiter-id :test #'eql))))))))

(defun queue-take-wait (q resume-once)
  "Suspendable take delivering `(cons t item)` or `(cons nil nil)` on shutdown via `resume-once`."
  (let ((immediate nil)
        (immediate-pair nil)
        (offerer nil)
        (waiter-id nil))
    (bt:with-lock-held ((queue-state-lock q))
      (cond
        ((> (queue-state-count q) 0)
         (let ((item (%q-pop-item-locked q)))
           (setf immediate t immediate-pair (cons t item))
           (when (and (not (queue-state-shutdown-p q))
                      (queue-state-offer-waiters q))
             (setf offerer (pop (queue-state-offer-waiters q)))
             (%q-push-item-locked q (q-offer-waiter-item offerer)))))
        ((queue-state-shutdown-p q)
         (setf immediate t immediate-pair (cons nil nil)))
        (t
         (setf waiter-id (queue-state-next-id q))
         (incf (queue-state-next-id q))
         (setf (queue-state-take-waiters q)
               (nconc (queue-state-take-waiters q)
                      (list (make-q-take-waiter :id waiter-id
                                                :resume-once resume-once)))))))
    (when offerer
      (funcall (q-offer-waiter-resume-once offerer) :succeeded t))
    (if immediate
        (progn
          (funcall resume-once :succeeded immediate-pair)
          nil)
        (lambda (outcome-kind)
          (when (eq outcome-kind :interrupted)
            (bt:with-lock-held ((queue-state-lock q))
              (setf (queue-state-take-waiters q)
                    (delete waiter-id (queue-state-take-waiters q)
                            :key #'q-take-waiter-id :test #'eql))))))))

(defun queue-shutdown (q)
  (let ((offerers nil)
        (takers nil))
    (bt:with-lock-held ((queue-state-lock q))
      (unless (queue-state-shutdown-p q)
        (setf (queue-state-shutdown-p q) t
              offerers (queue-state-offer-waiters q)
              takers (queue-state-take-waiters q)
              (queue-state-offer-waiters q) nil
              (queue-state-take-waiters q) nil)))
    (dolist (o offerers)
      (funcall (q-offer-waiter-resume-once o) :succeeded nil))
    (dolist (tk takers)
      (funcall (q-take-waiter-resume-once tk) :succeeded (cons nil nil)))
    *coalton-unit*))

;; --- PubSub (Fan-out over Bounded Subscriber Queues) ---
(defstruct (pubsub-state (:constructor %make-pubsub-state (sub-capacity)))
  (lock (bt:make-lock "effect-pubsub") :read-only t)
  (sub-capacity 1 :type (integer 1 *) :read-only t)
  (subscribers nil :type list)
  (shutdown-p nil :type boolean)
  (next-id 1 :type (integer 1 *)))

(defun make-pubsub-state (sub-capacity)
  (unless (and (integerp sub-capacity) (>= sub-capacity 1))
    (error "pubsub subscriber capacity must be >= 1, got ~S" sub-capacity))
  (%make-pubsub-state sub-capacity))

(defun pubsub-subscribe (ps)
  "Create a bounded subscriber queue and return `(cons queue unsubscribe-fn)`."
  (let ((sub-q (make-queue-state (pubsub-state-sub-capacity ps)))
        (sub-id nil))
    (bt:with-lock-held ((pubsub-state-lock ps))
      (if (pubsub-state-shutdown-p ps)
          (queue-shutdown sub-q)
          (progn
            (setf sub-id (pubsub-state-next-id ps))
            (incf (pubsub-state-next-id ps))
            (push (cons sub-id sub-q) (pubsub-state-subscribers ps)))))
    (cons sub-q
          (lambda ()
            (when sub-id
              (bt:with-lock-held ((pubsub-state-lock ps))
                (setf (pubsub-state-subscribers ps)
                      (delete sub-id (pubsub-state-subscribers ps)
                              :key #'car :test #'eql))))
            (queue-shutdown sub-q)))))

(defun pubsub-publish (ps item)
  "Publish `item` to all active subscribers (non-blocking bounded delivery). Returns count delivered."
  (let ((queues nil))
    (bt:with-lock-held ((pubsub-state-lock ps))
      (unless (pubsub-state-shutdown-p ps)
        (setf queues (mapcar #'cdr (pubsub-state-subscribers ps)))))
    (let ((delivered 0))
      (dolist (q queues delivered)
        (when (queue-try-offer q item)
          (incf delivered))))))

(defun pubsub-shutdown (ps)
  (let ((queues nil))
    (bt:with-lock-held ((pubsub-state-lock ps))
      (unless (pubsub-state-shutdown-p ps)
        (setf (pubsub-state-shutdown-p ps) t
              queues (mapcar #'cdr (pubsub-state-subscribers ps))
              (pubsub-state-subscribers ps) nil)))
    (dolist (q queues)
      (queue-shutdown q))
    *coalton-unit*))

;; --- Watch (Versioned Broadcast Cell) ---
(defstruct watch-waiter id seen-version resume-once)

(defstruct (watch-state (:constructor %make-watch-state (value)))
  (lock (bt:make-lock "effect-watch") :read-only t)
  value
  (version 0 :type (integer 0 *))
  (waiters nil :type list)
  (next-id 1 :type (integer 1 *)))

(defun make-watch-state (initial)
  (%make-watch-state initial))

(defun watch-get (w)
  (bt:with-lock-held ((watch-state-lock w))
    (watch-state-value w)))

(defun watch-version (w)
  (bt:with-lock-held ((watch-state-lock w))
    (watch-state-version w)))

(defun watch-set (w new-val)
  (let ((to-wake nil)
        (ver 0))
    (bt:with-lock-held ((watch-state-lock w))
      (incf (watch-state-version w))
      (setf (watch-state-value w) new-val
            ver (watch-state-version w)
            to-wake (nreverse (watch-state-waiters w))
            (watch-state-waiters w) nil))
    (dolist (waiter to-wake)
      (funcall (watch-waiter-resume-once waiter) :succeeded (cons ver new-val)))
    ver))

(defun watch-await-change (w seen-version resume-once)
  "Suspend until `(watch-version w) > seen-version`; delivers `(cons version value)`."
  (let ((immediate nil)
        (pair nil)
        (waiter-id nil))
    (bt:with-lock-held ((watch-state-lock w))
      (if (> (watch-state-version w) seen-version)
          (setf immediate t
                pair (cons (watch-state-version w) (watch-state-value w)))
          (progn
            (setf waiter-id (watch-state-next-id w))
            (incf (watch-state-next-id w))
            (push (make-watch-waiter :id waiter-id
                                     :seen-version seen-version
                                     :resume-once resume-once)
                  (watch-state-waiters w)))))
    (if immediate
        (progn
          (funcall resume-once :succeeded pair)
          nil)
        (lambda (outcome-kind)
          (when (eq outcome-kind :interrupted)
            (bt:with-lock-held ((watch-state-lock w))
              (setf (watch-state-waiters w)
                    (delete waiter-id (watch-state-waiters w)
                            :key #'watch-waiter-id :test #'eql))))))))

;; --- Reactivity (Keyed Invalidation Versions) ---
(defstruct (reactivity-state (:constructor make-reactivity-state ()))
  (lock (bt:make-lock "effect-reactivity") :read-only t)
  (table (make-hash-table :test 'equal) :read-only t))

(defun %reactivity-watch (r key)
  (bt:with-lock-held ((reactivity-state-lock r))
    (or (gethash key (reactivity-state-table r))
        (setf (gethash key (reactivity-state-table r))
              (make-watch-state 0)))))

(defun reactivity-version (r key)
  (watch-version (%reactivity-watch r key)))

(defun reactivity-invalidate (r key)
  (let ((w (%reactivity-watch r key)))
    (watch-set w (1+ (watch-version w)))))

(defun reactivity-await-change (r key seen-version resume-once)
  (watch-await-change (%reactivity-watch r key) seen-version resume-once))

