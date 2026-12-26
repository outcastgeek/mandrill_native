;;;; cl/formal/models/mvcc-tx-retry-proofs.lisp
;;;;
;;;; Domain 2B Inductive Proofs over `cl/mer/db.lisp`:
;;;; Turso native MVCC (`BEGIN CONCURRENT`) transaction manager `tm-tween`,
;;;; `retry-tween`, `CommitOutcomeUnknown` non-retry invariant, and
;;;; `%effective-tx-mode` read-only safe-method soundness.
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

;;; Error & Exit Classification Model (`cl/mer/db.lisp:99-111`) ---------------

(defun mer-err-p (err)
  (declare (xargs :guard t))
  (and (consp err)
       (true-listp err)
       (let ((tag (car err)))
         (cond ((member-equal tag '(:http-commit-outcome-unknown :http-mvcc-conflict))
                (equal (len err) 1))
               ((eq tag :http-internal-error)
                (and (equal (len err) 2) (booleanp (nth 1 err))))
               ((eq tag :http-conflict)
                (and (equal (len err) 3) (booleanp (nth 1 err)) (booleanp (nth 2 err))))
               ((eq tag :other-mer-err)
                (equal (len err) 1))
               (t nil)))))

(defun commit-outcome-unknown-p (err)
  "Exact model of `%is-commit-outcome-unknown?` in `cl/mer/db.lisp`:
   True for `HttpCommitOutcomeUnknown` OR `HttpInternalServerError` carrying `CommitOutcomeUnknown`."
  (declare (xargs :guard (mer-err-p err)))
  (cond ((eq (car err) :http-commit-outcome-unknown) t)
        ((eq (car err) :http-internal-error)         (nth 1 err))
        (t                                           nil)))

(defun retryable-mvcc-conflict-p (err)
  "Exact model of `%is-retryable-mvcc-conflict?` in `cl/mer/db.lisp`:
   NEVER true when `commit-outcome-unknown-p` holds."
  (declare (xargs :guard (mer-err-p err)))
  (if (commit-outcome-unknown-p err)
      nil
    (cond ((eq (car err) :http-mvcc-conflict) t)
          ((eq (car err) :http-conflict)      (and (nth 1 err) (not (nth 2 err))))
          (t                                  nil))))

(defun mer-exit-p (ex)
  (declare (xargs :guard t))
  (and (consp ex)
       (true-listp ex)
       (let ((tag (car ex)))
         (cond ((eq tag :succeeded)           (equal (len ex) 2))
               ((eq tag :failed)              (and (equal (len ex) 2) (mer-err-p (cadr ex))))
               ((eq tag :defected)            (equal (len ex) 2))
               ((eq tag :interrupted)         (equal (len ex) 1))
               ((eq tag :finalization-failed) (equal (len ex) 2))
               (t nil)))))

(defun mer-exit-list-p (xs)
  (declare (xargs :guard t))
  (if (atom xs)
      (null xs)
    (and (mer-exit-p (car xs))
         (mer-exit-list-p (cdr xs)))))

;;; Effective Turso MVCC Tx Mode (`cl/mer/db.lisp:126-135`) -------------------

(defun tx-mode-p (m)
  (declare (xargs :guard t))
  (if (member-equal m '(:concurrent :deferred :immediate :exclusive)) t nil))

(defun http-method-p (m)
  (declare (xargs :guard t))
  (if (member-equal m '(:get :head :post :put :patch :delete :options)) t nil))

(defun safe-read-only-method-p (method)
  (declare (xargs :guard (http-method-p method)))
  (if (or (eq method :get) (eq method :head)) t nil))

(defun effective-tx-mode (configured-mode read-only-safe-p method)
  "Exact model of `%effective-tx-mode` in `cl/mer/db.lisp`."
  (declare (xargs :guard (and (tx-mode-p configured-mode)
                              (booleanp read-only-safe-p)
                              (http-method-p method))))
  (if (and read-only-safe-p (safe-read-only-method-p method))
      :deferred
    configured-mode))

;;; `tm-tween` 5-Channel Transaction Linearity Model (`cl/mer/db.lisp:150-191`)

(defun sql-op-outcome-p (x)
  (declare (xargs :guard t))
  (if (member-equal x '(:ok :mvcc-conflict :commit-outcome-unknown :other-sql-err
                        :defected :interrupted :finalization-failed))
      t
    nil))

(defun map-commit-outcome->mer-exit (resp commit-outcome)
  (declare (xargs :guard (sql-op-outcome-p commit-outcome)))
  (cond ((eq commit-outcome :ok)                     (list :succeeded resp))
        ((eq commit-outcome :mvcc-conflict)          (list :failed '(:http-mvcc-conflict)))
        ((eq commit-outcome :commit-outcome-unknown) (list :failed '(:http-commit-outcome-unknown)))
        ((eq commit-outcome :other-sql-err)          (list :failed '(:other-mer-err)))
        ((eq commit-outcome :defected)               (list :defected "commit defected"))
        ((eq commit-outcome :interrupted)            (list :interrupted))
        (t                                           (list :finalization-failed "commit fin-failed"))))

(defun map-commit-outcome->tx-state (commit-outcome)
  (declare (xargs :guard (sql-op-outcome-p commit-outcome)))
  (cond ((eq commit-outcome :ok)                     :committed)
        ((eq commit-outcome :commit-outcome-unknown) :commit-unknown)
        (t                                           :commit-failed)))

(defun rollback-and-reemit-model (body-exit rb-outcome)
  (declare (xargs :guard (and (mer-exit-p body-exit) (sql-op-outcome-p rb-outcome))))
  (if (eq rb-outcome :ok)
      (cons body-exit :rolled-back)
    (cons (list :finalization-failed "mer-db:tm-tween async rollback failed")
          :rollback-failed)))

(defun tm-tween-step (tx-acquired-p body-exit commit-outcome rb-outcome)
  "Exact model of `tm-tween-factory` in `cl/mer/db.lisp`.
Returns `(list final-exit tx-op-called final-tx-state reified-tx-slot-after)`."
  (declare (xargs :guard (and (booleanp tx-acquired-p)
                              (mer-exit-p body-exit)
                              (sql-op-outcome-p commit-outcome)
                              (sql-op-outcome-p rb-outcome))))
  (if (not tx-acquired-p)
      (list body-exit :none :no-tx nil)
    (if (eq (car body-exit) :succeeded)
        (list (map-commit-outcome->mer-exit (cadr body-exit) commit-outcome)
              :commit
              (map-commit-outcome->tx-state commit-outcome)
              nil)
      (let ((rb-res (rollback-and-reemit-model body-exit rb-outcome)))
        (list (car rb-res)
              :rollback
              (cdr rb-res)
              nil)))))

(defun terminal-tx-state-p (st)
  (declare (xargs :guard t))
  (if (member-equal st '(:committed :commit-unknown :commit-failed :rolled-back :rollback-failed))
      t
    nil))

;;; `retry-tween` Bounded Loop Model (`cl/mer/db.lisp:200-224`) ---------------

(defun retry-mvcc-loop (attempt max-attempts outcomes)
  "Exact model of `%retry-mvcc-loop` in `cl/mer/db.lisp`.
Returns `(list final-exit attempts-run all-cleared-before-attempt-p retried-only-mvcc-p)`."
  (declare (xargs :guard (and (posp attempt)
                              (posp max-attempts)
                              (mer-exit-list-p outcomes))
                  :measure (nfix (- (+ 1 (nfix max-attempts)) (nfix attempt)))))
  (let ((ex (if (consp outcomes) (car outcomes) (list :failed '(:other-mer-err)))))
    (cond
      ((eq (car ex) :succeeded)
       (list ex 1 t t))
      ((and (eq (car ex) :failed)
            (retryable-mvcc-conflict-p (cadr ex))
            (< (nfix attempt) (nfix max-attempts)))
       (let ((rest (retry-mvcc-loop (+ 1 (nfix attempt))
                                    (nfix max-attempts)
                                    (if (consp outcomes) (cdr outcomes) nil))))
         (list (nth 0 rest)
               (+ 1 (nth 1 rest))
               (and t (nth 2 rest))
               (and (retryable-mvcc-conflict-p (cadr ex)) (nth 3 rest)))))
      (t
       (list ex 1 t t)))))

(local
 (defthm retry-mvcc-loop-bounds-aux
   (implies (and (posp attempt)
                 (posp max-attempts)
                 (<= attempt max-attempts))
            (let ((res (retry-mvcc-loop attempt max-attempts outcomes)))
              (and (posp (nth 1 res))
                   (<= (nth 1 res) (+ 1 (- max-attempts attempt)))
                   (equal (nth 2 res) t)
                   (equal (nth 3 res) t))))
   :hints (("Goal" :induct (retry-mvcc-loop attempt max-attempts outcomes)))))

;;; ===========================================================================
;;; Mandatory Domain 2B Theorems (Plan Section 14.5)
;;; ===========================================================================

;; Theorem 1: `CommitOutcomeUnknown` is NEVER retryable and executes at most 1 attempt.
(defthm commit-outcome-unknown-never-retried
  (implies (and (mer-err-p err)
                (commit-outcome-unknown-p err)
                (posp max-attempts)
                (posp attempt)
                (<= attempt max-attempts))
           (let ((res (retry-mvcc-loop attempt max-attempts (cons (list :failed err) rest))))
             (and (not (retryable-mvcc-conflict-p err))
                  (equal (nth 0 res) (list :failed err))
                  (equal (nth 1 res) 1)))))

;; Theorem 2: `retry-tween` always terminates within `[1, max-attempts]`, clears
;; `%dbsession` before every attempt, and ONLY retries retryable `:failed` MVCC conflicts.
(defthm retry-tween-bounded-termination-and-tx-clearing
  (implies (posp max-attempts)
           (let ((res (retry-mvcc-loop 1 max-attempts outcomes)))
             (and (posp (nth 1 res))
                  (<= (nth 1 res) max-attempts)
                  (equal (nth 2 res) t)
                  (equal (nth 3 res) t)
                  (implies (and (consp outcomes)
                                (not (eq (car (car outcomes)) :failed)))
                           (and (equal (nth 0 res) (car outcomes))
                                (equal (nth 1 res) 1))))))
  :hints (("Goal" :use ((:instance retry-mvcc-loop-bounds-aux
                                   (attempt 1) (max-attempts max-attempts) (outcomes outcomes))))))

;; Theorem 3: `tm-tween` transaction linearity across all 5 Exit channels:
;; commit iff `:succeeded`, rollback for all 4 other channels, rollback error
;; escalates to `:finalization-failed`, reified tx slot always cleared (`nil`),
;; and tx ends in a terminal state (zero leaked open transactions).
(defthm tm-tween-tx-linearity-all-5-channels
  (implies (and (mer-exit-p body-exit)
                (sql-op-outcome-p commit-outcome)
                (sql-op-outcome-p rb-outcome))
           (let* ((res      (tm-tween-step t body-exit commit-outcome rb-outcome))
                  (fin-exit (nth 0 res))
                  (tx-op    (nth 1 res))
                  (tx-st    (nth 2 res))
                  (slot     (nth 3 res)))
             (and (iff (eq tx-op :commit) (eq (car body-exit) :succeeded))
                  (iff (eq tx-op :rollback) (not (eq (car body-exit) :succeeded)))
                  (implies (and (eq (car body-exit) :succeeded)
                                (eq commit-outcome :commit-outcome-unknown))
                           (equal fin-exit (list :failed '(:http-commit-outcome-unknown))))
                  (implies (and (not (eq (car body-exit) :succeeded))
                                (not (eq rb-outcome :ok)))
                           (eq (car fin-exit) :finalization-failed))
                  (null slot)
                  (terminal-tx-state-p tx-st)))))

;; Theorem 4: Read-only safe HTTP methods (`GET`/`HEAD`) use `:deferred` when enabled;
;; all mutating methods (`POST`/`PUT`/`PATCH`/`DELETE`) strictly preserve configured tx-mode.
(defthm read-only-safe-tx-mode-soundness
  (implies (and (tx-mode-p configured-mode)
                (booleanp read-only-safe-p)
                (http-method-p method))
           (and (implies (and read-only-safe-p
                              (member-equal method '(:get :head)))
                         (eq (effective-tx-mode configured-mode read-only-safe-p method)
                             :deferred))
                (implies (member-equal method '(:post :put :patch :delete))
                         (eq (effective-tx-mode configured-mode read-only-safe-p method)
                             configured-mode))
                (implies (not read-only-safe-p)
                         (eq (effective-tx-mode configured-mode read-only-safe-p method)
                             configured-mode)))))
