;;;; cl/formal/models/effect-exit-scope-proofs.lisp
;;;;
;;;; Domain 2A Inductive Proofs over `cl/effect/exit.lisp` and `cl/effect/scope.lisp`:
;;;; 5-channel `Exit :e :a` algebra, `Scope` LIFO uninterruptible finalization,
;;;; closed-scope immediate finalizer execution, and `eff-bracket` total release.
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "std/lists/top" :dir :system)

;;; 5-Channel `Exit` Model (`cl/effect/exit.lisp`) ----------------------------

(defun exit-p (ex)
  (declare (xargs :guard t))
  (and (consp ex)
       (true-listp ex)
       (let ((tag (car ex)))
         (cond ((member-equal tag '(:succeeded :failed))
                (equal (len ex) 2))
               ((member-equal tag '(:defected :finalization-failed))
                (and (equal (len ex) 2) (stringp (cadr ex))))
               ((eq tag :interrupted)
                (equal (len ex) 1))
               (t nil)))))

(defun exit-tag (ex)
  (declare (xargs :guard (exit-p ex)))
  (car ex))

(defun exit-to-result-model (ex)
  (declare (xargs :guard (exit-p ex)))
  (if (eq (car ex) :succeeded)
      (list :ok (cadr ex))
    (list :err ex)))

(defun exit-from-result-model (res)
  (declare (xargs :guard (and (consp res) (equal (len res) 2))))
  (if (eq (car res) :ok)
      (list :succeeded (cadr res))
    (list :failed (cadr res))))

(defun exit-or-else-model (ex fallback)
  (declare (xargs :guard (exit-p ex)))
  (if (eq (car ex) :succeeded)
      (cadr ex)
    fallback))

(defthm exit-5-channel-algebra-laws
  (and (implies (exit-p ex)
                (equal (equal (car (exit-to-result-model ex)) :ok)
                       (eq (exit-tag ex) :succeeded)))
       (equal (exit-to-result-model (exit-from-result-model (list :ok v)))
              (list :ok v))
       (equal (exit-from-result-model (list :err e))
              (list :failed e))
       (implies (exit-p ex)
                (iff (equal (exit-or-else-model ex fallback) (cadr ex))
                     (or (eq (exit-tag ex) :succeeded)
                         (equal fallback (cadr ex)))))))

;;; `Scope` LIFO Finalization Model (`cl/effect/scope.lisp`) ------------------

(defun fin-entry-p (f)
  (declare (xargs :guard t))
  (and (consp f)
       (exit-p (cdr f))))

(defun fin-list-p (xs)
  (declare (xargs :guard t))
  (if (atom xs)
      (null xs)
    (and (fin-entry-p (car xs))
         (fin-list-p (cdr xs)))))

(defun fin-ids (xs)
  (declare (xargs :guard (fin-list-p xs)))
  (if (atom xs)
      nil
    (cons (caar xs) (fin-ids (cdr xs)))))

(defun finalizer-exit-error (fin-ex)
  "Exact model of `%finalizer-exit-error` in `cl/effect/scope.lisp`."
  (declare (xargs :guard (exit-p fin-ex)))
  (let ((tag (car fin-ex)))
    (cond ((eq tag :succeeded)           nil)
          ((eq tag :failed)              (list :failed-err (cadr fin-ex)))
          ((eq tag :defected)            (cadr fin-ex))
          ((eq tag :interrupted)         "scope finalizer interrupted")
          ((eq tag :finalization-failed) (cadr fin-ex))
          (t                             "unknown"))))

(defun scope-p (sc)
  (declare (xargs :guard t))
  (and (true-listp sc)
       (equal (len sc) 2)
       (booleanp (nth 0 sc))
       (fin-list-p (nth 1 sc))))

(defun make-scope (closed-p fins)
  (declare (xargs :guard (and (booleanp closed-p) (fin-list-p fins))))
  (list closed-p fins))

(defun scope-closed-p (sc)
  (declare (xargs :guard (scope-p sc)))
  (nth 0 sc))

(defun scope-fins (sc)
  (declare (xargs :guard (scope-p sc)))
  (nth 1 sc))

(defun scope-add-finalizer-step (sc fin)
  "Model of `scope-add-finalizer-exit`: pushes onto open scope; runs immediately if closed."
  (declare (xargs :guard (and (scope-p sc) (fin-entry-p fin))))
  (if (scope-closed-p sc)
      (cons sc (list (car fin)))
    (cons (make-scope nil (cons fin (scope-fins sc)))
          nil)))

(defun register-finalizers-in-order (sc reg-list)
  "Register a chronological list of finalizers onto scope SC."
  (declare (xargs :guard (and (scope-p sc) (fin-list-p reg-list))))
  (if (atom reg-list)
      sc
    (register-finalizers-in-order
     (car (scope-add-finalizer-step sc (car reg-list)))
     (cdr reg-list))))

(defun run-scope-finalizers (fins first-err)
  "Exact model of `%run-scope-finalizers`: runs ALL finalizers in LIFO order,
returning `(cons invoked-ids final-first-err)`."
  (declare (xargs :guard (fin-list-p fins)))
  (if (atom fins)
      (cons nil first-err)
    (let* ((fin      (car fins))
           (fin-err  (finalizer-exit-error (cdr fin)))
           (next-err (if first-err first-err fin-err))
           (rest-res (run-scope-finalizers (cdr fins) next-err)))
      (cons (cons (car fin) (car rest-res))
            (cdr rest-res)))))

(defun first-failing-fin-error (fins)
  "Specification of the first failing finalizer error in execution order."
  (declare (xargs :guard (fin-list-p fins)))
  (if (atom fins)
      nil
    (let ((err (finalizer-exit-error (cdar fins))))
      (if err
          err
        (first-failing-fin-error (cdr fins))))))

(defun close-scope (sc primary-exit)
  "Exact model of `%close-scope`: takes all finalizers, marks scope closed,
runs every finalizer in LIFO order, and escalates first finalizer error if any."
  (declare (xargs :guard (and (scope-p sc) (exit-p primary-exit))))
  (let* ((fins   (scope-fins sc))
         (closed (make-scope t nil))
         (res    (run-scope-finalizers fins nil))
         (inv    (car res))
         (ferr   (cdr res)))
    (list closed
          inv
          ferr
          (if ferr (list :finalization-failed ferr) primary-exit))))

;;; Helper Lemmas -------------------------------------------------------------

(defthm fin-ids-of-append
  (equal (fin-ids (append a b))
         (append (fin-ids a) (fin-ids b))))

(defthm fin-ids-of-rev
  (equal (fin-ids (acl2::rev xs))
         (acl2::rev (fin-ids xs))))

(local
 (defun reg-acc-induct (reg-list acc)
   (if (atom reg-list)
       acc
     (reg-acc-induct (cdr reg-list) (cons (car reg-list) acc)))))

(defthm register-finalizers-accumulates-revappend
  (equal (register-finalizers-in-order (make-scope nil acc) reg-list)
         (make-scope nil (append (acl2::rev reg-list) acc)))
  :hints (("Goal" :induct (reg-acc-induct reg-list acc))))

(local (in-theory (disable finalizer-exit-error)))

(defthm run-scope-finalizers-invokes-all-ids
  (equal (car (run-scope-finalizers fins first-err))
         (fin-ids fins)))

(defthm run-scope-finalizers-preserves-first-error
  (equal (cdr (run-scope-finalizers fins first-err))
         (if first-err
             first-err
           (first-failing-fin-error fins)))
  :hints (("Goal" :induct (run-scope-finalizers fins first-err))))

;;; ===========================================================================
;;; Mandatory Domain 2A Theorems (Plan Section 14.5)
;;; ===========================================================================

;; Theorem 1: Scope LIFO total finalization — every registered finalizer runs
;; in exact LIFO order even when earlier finalizers fail/defect/interrupt,
;; preserves the first error, and leaves the scope closed with no pending fins.
(defthm scope-lifo-total-finalization
  (implies (and (fin-list-p reg-list)
                (exit-p primary-exit))
           (let* ((populated (register-finalizers-in-order (make-scope nil nil) reg-list))
                  (closed-res (close-scope populated primary-exit))
                  (closed-sc  (nth 0 closed-res))
                  (invoked    (nth 1 closed-res))
                  (first-err  (nth 2 closed-res))
                  (final-exit (nth 3 closed-res)))
             (and (scope-closed-p closed-sc)
                  (null (scope-fins closed-sc))
                  (equal invoked (acl2::rev (fin-ids reg-list)))
                  (equal first-err (first-failing-fin-error (acl2::rev reg-list)))
                  (equal final-exit
                         (if (first-failing-fin-error (acl2::rev reg-list))
                             (list :finalization-failed (first-failing-fin-error (acl2::rev reg-list)))
                           primary-exit)))))
  :hints (("Goal" :use ((:instance register-finalizers-accumulates-revappend
                                   (acc nil) (reg-list reg-list)))
                  :in-theory (disable register-finalizers-in-order
                                      run-scope-finalizers
                                      first-failing-fin-error
                                      fin-list-p
                                      exit-p
                                      acl2::rev))))

;; Theorem 2: Adding a finalizer to an already-closed scope executes it
;; immediately without mutating the closed scope state.
(defthm scope-closed-add-runs-immediately-without-mutation
  (implies (and (scope-p sc)
                (scope-closed-p sc)
                (fin-entry-p fin))
           (let ((res (scope-add-finalizer-step sc fin)))
             (and (equal (car res) sc)
                  (scope-closed-p (car res))
                  (equal (cdr res) (list (car fin)))))))

;; Theorem 3: `eff-bracket` (`with-scope` + `acquire-release-exit`) always
;; invokes `release` exactly once and closes the scope across all 5 Exit channels.
(defun eff-bracket-model (release-id release-exit use-exit)
  (declare (xargs :guard (and (exit-p release-exit) (exit-p use-exit))))
  (let* ((sc1 (car (scope-add-finalizer-step (make-scope nil nil)
                                             (cons release-id release-exit)))))
    (close-scope sc1 use-exit)))

(defthm eff-bracket-always-releases-all-5-channels
  (implies (and (exit-p release-exit)
                (exit-p use-exit))
           (let ((res (eff-bracket-model release-id release-exit use-exit)))
             (and (scope-closed-p (nth 0 res))
                  (null (scope-fins (nth 0 res)))
                  (equal (nth 1 res) (list release-id))
                  (implies (eq (exit-tag release-exit) :succeeded)
                           (equal (nth 3 res) use-exit))
                  (implies (not (eq (exit-tag release-exit) :succeeded))
                           (eq (car (nth 3 res)) :finalization-failed)))))
  :hints (("Goal" :in-theory (enable finalizer-exit-error))))
