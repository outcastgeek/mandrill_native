;;;; cl/effect_rayon/lisp-pool.lisp
;;;;
;;;; 1. Contiguous FIPS 180-4 32-byte SHA-256 digest unpacking for
;;;;    `mandrill_rayon_submit_hash_batch` (`crates/mandrill_runtime/src/rayon_ops.rs`).
;;;; 2. Dedicated bounded SBCL `sb-thread` CPU worker pool executing pure Coalton/Lisp
;;;;    thunks without ever crossing foreign Rust Rayon OS threads into SBCL.

(in-package #:effect-rayon-internal)

;; `ParallelHashBatch` digest unpacking (FIPS 180-4 32-byte SHA-256) -----------

(defconstant +sha256-digest-bytes+ 32)

(defun unpack-hash-batch-digests (flat-octets expected-count ok-fn err-fn)
  "Split concatenated 32-byte SHA-256 digests into EXPECTED-COUNT vectors via OK-FN / ERR-FN."
  (let ((expected-bytes (* expected-count +sha256-digest-bytes+))
        (actual-bytes (length flat-octets)))
    (if (/= actual-bytes expected-bytes)
        (coalton:call-coalton-function
         err-fn (format nil "parallel hash batch output length mismatch: expected ~D bytes, got ~D"
                        expected-bytes actual-bytes))
        (coalton:call-coalton-function
         ok-fn
         (loop for i from 0 below expected-count
               for start = (* i +sha256-digest-bytes+)
               for digest = (make-array +sha256-digest-bytes+ :element-type '(unsigned-byte 8))
               do (replace digest flat-octets :start2 start :end2 (+ start +sha256-digest-bytes+))
               collect digest)))))

(defun %read-batch-u32-le (octets pos)
  (logior (aref octets pos)
          (ash (aref octets (+ pos 1)) 8)
          (ash (aref octets (+ pos 2)) 16)
          (ash (aref octets (+ pos 3)) 24)))

(defun unpack-compress-batch (flat-octets expected-count ok-fn err-fn)
  "Unpack Rust's `[count: u32 LE][len_0: u32 LE][bytes_0]...` Zstd compress-batch frame."
  (let ((total (length flat-octets)))
    (when (< total 4)
      (return-from unpack-compress-batch
        (coalton:call-coalton-function err-fn "compress batch payload truncated before item count")))
    (let ((count (%read-batch-u32-le flat-octets 0))
          (pos 4)
          (items nil))
      (when (/= count expected-count)
        (return-from unpack-compress-batch
          (coalton:call-coalton-function
           err-fn (format nil "compress batch count mismatch: expected ~D, got ~D" expected-count count))))
      (dotimes (_ count)
        (when (> (+ pos 4) total)
          (return-from unpack-compress-batch
            (coalton:call-coalton-function err-fn "compress batch payload truncated before item length")))
        (let ((item-len (%read-batch-u32-le flat-octets pos)))
          (incf pos 4)
          (when (> (+ pos item-len) total)
            (return-from unpack-compress-batch
              (coalton:call-coalton-function err-fn "compress batch payload truncated inside item bytes")))
          (let ((vec (make-array item-len :element-type '(unsigned-byte 8))))
            (replace vec flat-octets :start2 pos :end2 (+ pos item-len))
            (incf pos item-len)
            (push vec items))))
      (when (/= pos total)
        (return-from unpack-compress-batch
          (coalton:call-coalton-function err-fn "compress batch payload contains trailing unconsumed bytes")))
      (coalton:call-coalton-function ok-fn (nreverse items)))))

;; Bounded SBCL `sb-thread` CPU worker pool ------------------------------------

(defstruct (fifo-queue (:conc-name %fifo-))
  (head nil :type list)
  (tail nil :type list)
  (count 0 :type (integer 0 *)))

(defun %fifo-push (q item)
  (let ((cell (cons item nil)))
    (if (null (%fifo-head q))
        (setf (%fifo-head q) cell (%fifo-tail q) cell)
        (setf (cdr (%fifo-tail q)) cell (%fifo-tail q) cell))
    (incf (%fifo-count q))
    item))

(defun %fifo-pop (q)
  (let ((head (%fifo-head q)))
    (when head
      (let ((item (car head))
            (next (cdr head)))
        (setf (%fifo-head q) next)
        (when (null next) (setf (%fifo-tail q) nil))
        (decf (%fifo-count q))
        item))))

(defun %fifo-remove (q target)
  (loop with prev = nil
        for cur = (%fifo-head q) then (cdr cur)
        while cur
        do (when (eq (car cur) target)
             (let ((next (cdr cur)))
               (if prev (setf (cdr prev) next) (setf (%fifo-head q) next))
               (when (null next) (setf (%fifo-tail q) prev))
               (decf (%fifo-count q))
               (return t)))
           (setf prev cur)
        finally (return nil)))

(defun %fifo-drain-list (q)
  (prog1 (%fifo-head q)
    (setf (%fifo-head q) nil (%fifo-tail q) nil (%fifo-count q) 0)))

(defstruct cpu-job
  (thunk nil :read-only t)
  (resume-once nil :read-only t)
  (cancelled-p nil :type boolean))

(defstruct offer-waiter
  (job nil :read-only t)
  (cancelled-p nil :type boolean))

(defstruct (lisp-cpu-pool (:constructor %make-lisp-cpu-pool)
                          (:conc-name %pool-))
  (worker-count 1 :type (integer 1 *) :read-only t)
  (queue-capacity 1 :type (integer 1 *) :read-only t)
  (lock (bt:make-lock "mandrill-lisp-cpu-pool") :read-only t)
  (work-cv (bt:make-condition-variable :name "mandrill-lisp-cpu-work") :read-only t)
  (jobs (make-fifo-queue) :type fifo-queue :read-only t)
  (waiters (make-fifo-queue) :type fifo-queue :read-only t)
  (active-workers 0 :type (integer 0 *))
  (completed-jobs 0 :type (integer 0 *))
  (failed-jobs 0 :type (integer 0 *))
  (closed-p nil :type boolean)
  (running-p nil :type boolean)
  (worker-threads nil :type list))

(defun %enqueue-job-locked (pool job)
  (%fifo-push (%pool-jobs pool) job)
  (bt:condition-notify (%pool-work-cv pool)))

(defun %promote-waiters-locked (pool)
  (loop while (and (not (%pool-closed-p pool))
                   (< (%fifo-count (%pool-jobs pool)) (%pool-queue-capacity pool))
                   (%fifo-head (%pool-waiters pool)))
        do (let ((waiter (%fifo-pop (%pool-waiters pool))))
             (unless (offer-waiter-cancelled-p waiter)
               (let ((job (offer-waiter-job waiter)))
                 (unless (cpu-job-cancelled-p job)
                   (%enqueue-job-locked pool job)))))))

(defun %worker-loop (pool)
  (loop
    (let ((job
            (bt:with-lock-held ((%pool-lock pool))
              (loop
                (cond
                  ((%fifo-head (%pool-jobs pool))
                   (let ((next-job (%fifo-pop (%pool-jobs pool))))
                     (%promote-waiters-locked pool)
                     (unless (cpu-job-cancelled-p next-job)
                       (incf (%pool-active-workers pool))
                       (return next-job))))
                  ((%pool-closed-p pool)
                   (bt:condition-notify (%pool-work-cv pool))
                   (return nil))
                  (t
                   (bt:condition-wait (%pool-work-cv pool) (%pool-lock pool))))))))
      (unless job (return))
      (let ((ok-p nil) (result nil) (err-msg nil))
        (handler-case
            (setf result (coalton:call-coalton-function (cpu-job-thunk job))
                  ok-p t)
          (error (c)
            (setf err-msg (princ-to-string c)
                  ok-p nil)))
        (bt:with-lock-held ((%pool-lock pool))
          (decf (%pool-active-workers pool))
          (if ok-p (incf (%pool-completed-jobs pool)) (incf (%pool-failed-jobs pool))))
        (if ok-p
            (funcall (cpu-job-resume-once job) :succeeded result)
            (funcall (cpu-job-resume-once job) :defected err-msg))))))

(defun make-lisp-cpu-pool (worker-count queue-capacity)
  (unless (and (integerp worker-count) (>= worker-count 1))
    (error "LispCpuPool worker-count must be >= 1, got ~S" worker-count))
  (unless (and (integerp queue-capacity) (>= queue-capacity 1))
    (error "LispCpuPool queue-capacity must be >= 1, got ~S" queue-capacity))
  (let* ((pool (%make-lisp-cpu-pool :worker-count worker-count
                                    :queue-capacity queue-capacity
                                    :running-p t))
         (threads (loop for i from 0 below worker-count
                        collect (bt:make-thread (lambda () (%worker-loop pool))
                                                :name (format nil "mandrill-lisp-cpu-~D" i)))))
    (bt:with-lock-held ((%pool-lock pool))
      (setf (%pool-worker-threads pool) threads))
    pool))

(defun lisp-cpu-pool-submit-wait (pool thunk resume-once closed-error)
  (let ((job (make-cpu-job :thunk thunk :resume-once resume-once))
        (waiter nil)
        (rejected-closed nil))
    (bt:with-lock-held ((%pool-lock pool))
      (cond
        ((%pool-closed-p pool) (setf rejected-closed t))
        ((< (%fifo-count (%pool-jobs pool)) (%pool-queue-capacity pool))
         (%enqueue-job-locked pool job))
        (t
         (setf waiter (make-offer-waiter :job job))
         (%fifo-push (%pool-waiters pool) waiter))))
    (if rejected-closed
        (progn (funcall resume-once :failed closed-error) nil)
        (lambda (outcome-kind)
          (when (eq outcome-kind :interrupted)
            (bt:with-lock-held ((%pool-lock pool))
              (setf (cpu-job-cancelled-p job) t)
              (when waiter
                (setf (offer-waiter-cancelled-p waiter) t)
                (%fifo-remove (%pool-waiters pool) waiter))
              (when (%fifo-remove (%pool-jobs pool) job)
                (%promote-waiters-locked pool))))))))

(defun lisp-cpu-pool-try-submit-wait (pool thunk resume-once closed-error queue-full-error)
  (let ((job (make-cpu-job :thunk thunk :resume-once resume-once))
        (reject-kind nil))
    (bt:with-lock-held ((%pool-lock pool))
      (cond
        ((%pool-closed-p pool) (setf reject-kind :closed))
        ((>= (%fifo-count (%pool-jobs pool)) (%pool-queue-capacity pool))
         (setf reject-kind :full))
        (t (%enqueue-job-locked pool job))))
    (case reject-kind
      (:closed (funcall resume-once :failed closed-error) nil)
      (:full   (funcall resume-once :failed queue-full-error) nil)
      (otherwise
       (lambda (outcome-kind)
         (when (eq outcome-kind :interrupted)
           (bt:with-lock-held ((%pool-lock pool))
             (setf (cpu-job-cancelled-p job) t)
             (when (%fifo-remove (%pool-jobs pool) job)
               (%promote-waiters-locked pool)))))))))

(defun lisp-cpu-pool-shutdown (pool drain-p closed-error)
  (let ((workers nil) (dropped-waiters nil) (dropped-jobs nil))
    (bt:with-lock-held ((%pool-lock pool))
      (when (and (%pool-closed-p pool) (null (%pool-worker-threads pool)))
        (return-from lisp-cpu-pool-shutdown nil))
      (setf (%pool-closed-p pool) t
            dropped-waiters (%fifo-drain-list (%pool-waiters pool)))
      (unless drain-p
        (setf dropped-jobs (%fifo-drain-list (%pool-jobs pool))))
      (setf workers (%pool-worker-threads pool)
            (%pool-worker-threads pool) nil)
      (bt:condition-notify (%pool-work-cv pool)))
    (dolist (waiter dropped-waiters)
      (setf (offer-waiter-cancelled-p waiter) t)
      (let ((job (offer-waiter-job waiter)))
        (setf (cpu-job-cancelled-p job) t)
        (ignore-errors (funcall (cpu-job-resume-once job) :failed closed-error))))
    (dolist (job dropped-jobs)
      (setf (cpu-job-cancelled-p job) t)
      (ignore-errors (funcall (cpu-job-resume-once job) :failed closed-error)))
    (loop repeat (1+ (length workers)) do
      (bt:with-lock-held ((%pool-lock pool))
        (bt:condition-notify (%pool-work-cv pool))))
    (let ((self (bt:current-thread)))
      (dolist (w workers)
        (unless (eq w self) (bt:join-thread w))))
    (bt:with-lock-held ((%pool-lock pool))
      (setf (%pool-running-p pool) nil))
    t))

(defun lisp-cpu-pool-closed-p (pool)
  (bt:with-lock-held ((%pool-lock pool)) (%pool-closed-p pool)))

(defun lisp-cpu-pool-stats (pool make-stats)
  (multiple-value-bind (workers cap queued active completed failed closed-p)
      (bt:with-lock-held ((%pool-lock pool))
        (values (%pool-worker-count pool)
                (%pool-queue-capacity pool)
                (%fifo-count (%pool-jobs pool))
                (%pool-active-workers pool)
                (%pool-completed-jobs pool)
                (%pool-failed-jobs pool)
                (not (null (%pool-closed-p pool)))))
    (coalton:call-coalton-function
     make-stats workers cap queued active completed failed closed-p)))
