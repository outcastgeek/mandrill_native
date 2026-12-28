;;;; cl/formal/models/sql-config-telemetry-proofs.lisp
;;;;
;;;; Domain 20 Inductive Proofs over `cl/formal/kernels/sql-config-kernel.lisp`
;;;; extending Domain 11 (`sql-tx-savepoint-proofs.lisp`) to full
;;;; `crates/effect_sql` guarantees:
;;;;   1. Connect / Pool / Encryption / Sync / Journal-Name fail-closed soundness
;;;;   2. `SqlMigrator` `no_tx` + `MaintenanceGuard` + `DirtyMigration(ver, dir)`
;;;;      inductive state machine across ALL 5 `Exit` channels
;;;;   3. `SqlObservation` panic/error non-interference, outcome-counter
;;;;      conservation across arbitrary traces, and strict redaction
;;;;   4. `NativeCursor` linearity (tx-settle & pool-close rejection while open,
;;;;      zero dangling cursors on shutdown/traces) and `RowLimit` inductive bound
;;;;   5. Pairwise distinctness & non-collapse of SQL error-code mapping
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/sql-config-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)

;;; ===========================================================================
;;; Part 1: Connect / Pool / Encryption / Sync / Journal-Name Fail-Closed Proofs
;;; ===========================================================================

(defthm sqlcfg-flags-valid-bounds
  (iff (mandrill-formal-kernels::sqlcfg-flags-valid-p flags)
       (and (natp flags) (<= flags 511))))

(defthm sqlcfg-all-flag-constants-valid
  (and (mandrill-formal-kernels::sqlcfg-flags-valid-p
        (mandrill-formal-kernels::sqlcfg-flag-mvcc))
       (mandrill-formal-kernels::sqlcfg-flags-valid-p
        (mandrill-formal-kernels::sqlcfg-flag-read-only))
       (mandrill-formal-kernels::sqlcfg-flags-valid-p
        (mandrill-formal-kernels::sqlcfg-flag-create-if-missing))
       (mandrill-formal-kernels::sqlcfg-flags-valid-p
        (mandrill-formal-kernels::sqlcfg-flag-shared-cache))
       (mandrill-formal-kernels::sqlcfg-flags-valid-p
        (mandrill-formal-kernels::sqlcfg-flag-immutable))
       (mandrill-formal-kernels::sqlcfg-flags-valid-p
        (mandrill-formal-kernels::sqlcfg-flag-test-before-acquire))
       (mandrill-formal-kernels::sqlcfg-flags-valid-p
        (mandrill-formal-kernels::sqlcfg-flag-foreign-keys))
       (mandrill-formal-kernels::sqlcfg-flags-valid-p
        (mandrill-formal-kernels::sqlcfg-flag-log-statements))
       (mandrill-formal-kernels::sqlcfg-flags-valid-p
        (mandrill-formal-kernels::sqlcfg-flag-log-slow-statements))
       (mandrill-formal-kernels::sqlcfg-flags-valid-p
        (mandrill-formal-kernels::sqlcfg-flags-valid-mask))
       (not (mandrill-formal-kernels::sqlcfg-flags-valid-p 512))))

(defthm sqlcfg-experimental-mask-bounds
  (and (iff (mandrill-formal-kernels::sqlcfg-experimental-mask-valid-p mask)
            (and (natp mask) (<= mask 511)))
       (not (mandrill-formal-kernels::sqlcfg-experimental-mask-valid-p 512))))

(defthm sqlcfg-sync-flags-valid-bounds
  (and (iff (mandrill-formal-kernels::sqlcfg-sync-flags-valid-p sync-flags)
            (and (natp sync-flags) (<= sync-flags 15)))
       (not (mandrill-formal-kernels::sqlcfg-sync-flags-valid-p 16))))

(defthm sqlcfg-pool-zero-max-conns-rejected
  (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
          url-nonempty is-memory-db min-conns 0 idle-ms max-lifetime-ms
          flags exp-mask cipher-present hexkey-present hexkey-valid-hex hexkey-len
          sync-enabled)
         nil))

(defthm sqlcfg-pool-min-gt-max-rejected
  (implies (and (natp min-conns)
                (posp max-conns)
                (> min-conns max-conns))
           (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
                   url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
                   flags exp-mask cipher-present hexkey-present hexkey-valid-hex hexkey-len
                   sync-enabled)
                  nil)))

(defthm sqlcfg-pool-idle-gt-max-lifetime-rejected
  (implies (and (posp idle-ms)
                (posp max-lifetime-ms)
                (> idle-ms max-lifetime-ms))
           (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
                   url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
                   flags exp-mask cipher-present hexkey-present hexkey-valid-hex hexkey-len
                   sync-enabled)
                  nil)))

(defthm sqlcfg-pool-empty-url-rejected
  (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
          nil is-memory-db min-conns max-conns idle-ms max-lifetime-ms
          flags exp-mask cipher-present hexkey-present hexkey-valid-hex hexkey-len
          sync-enabled)
         nil))

(defthm sqlcfg-pool-read-only-and-create-if-missing-rejected
  (implies (and (mandrill-formal-kernels::sqlcfg-flag-set-p
                 flags (mandrill-formal-kernels::sqlcfg-flag-read-only))
                (mandrill-formal-kernels::sqlcfg-flag-set-p
                 flags (mandrill-formal-kernels::sqlcfg-flag-create-if-missing)))
           (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
                   url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
                   flags exp-mask cipher-present hexkey-present hexkey-valid-hex hexkey-len
                   sync-enabled)
                  nil)))

(defthm sqlcfg-pool-read-only-plus-create-bitmask-6-rejected
  (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
          url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
          6 exp-mask cipher-present hexkey-present hexkey-valid-hex hexkey-len
          sync-enabled)
         nil))

(defthm sqlcfg-pool-unknown-flags-rejected
  (implies (and (natp flags) (> flags 511))
           (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
                   url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
                   flags exp-mask cipher-present hexkey-present hexkey-valid-hex hexkey-len
                   sync-enabled)
                  nil)))

(defthm sqlcfg-pool-unknown-exp-mask-rejected
  (implies (and (natp exp-mask) (> exp-mask 511))
           (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
                   url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
                   flags exp-mask cipher-present hexkey-present hexkey-valid-hex hexkey-len
                   sync-enabled)
                  nil)))

(defthm sqlcfg-encryption-half-specified-rejected
  (and (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
               url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
               flags exp-mask t nil hexkey-valid-hex hexkey-len sync-enabled)
              nil)
       (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
               url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
               flags exp-mask nil t hexkey-valid-hex hexkey-len sync-enabled)
              nil)))

(defthm sqlcfg-encryption-non-hex-key-rejected
  (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
          url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
          flags exp-mask t t nil hexkey-len sync-enabled)
         nil))

(defthm sqlcfg-encryption-bad-length-rejected
  (implies (and (not (equal hexkey-len 32))
                (not (equal hexkey-len 64)))
           (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
                   url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
                   flags exp-mask t t hexkey-valid-hex hexkey-len sync-enabled)
                  nil)))

(defthm sqlcfg-encryption-valid-128-and-256-accepted
  (and (mandrill-formal-kernels::sqlcfg-encryption-pair-valid-p nil nil nil 0)
       (mandrill-formal-kernels::sqlcfg-encryption-pair-valid-p t t t 32)
       (mandrill-formal-kernels::sqlcfg-encryption-pair-valid-p t t t 64)))

(defthm sqlcfg-sync-on-memory-db-rejected
  (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
          url-nonempty t min-conns max-conns idle-ms max-lifetime-ms
          flags exp-mask cipher-present hexkey-present hexkey-valid-hex hexkey-len
          t)
         nil))

(defthm sqlcfg-sync-on-read-only-rejected
  (implies (mandrill-formal-kernels::sqlcfg-flag-set-p
            flags (mandrill-formal-kernels::sqlcfg-flag-read-only))
           (equal (mandrill-formal-kernels::sqlcfg-validate-pool-config-p
                   url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
                   flags exp-mask cipher-present hexkey-present hexkey-valid-hex hexkey-len
                   t)
                  nil)))

(defthm sqlcfg-journal-name-invariants
  (iff (mandrill-formal-kernels::sqlcfg-journal-name-valid-p
        name-nonempty name-len all-ident-chars-p)
       (and (equal name-nonempty t)
            (posp name-len)
            (<= name-len 128)
            (equal all-ident-chars-p t))))

;;; ===========================================================================
;;; Part 2: `SqlMigrator` `no_tx` + `MaintenanceGuard` + `DirtyMigration`
;;;         Inductive State Machine across ALL 5 `Exit` Channels
;;; ===========================================================================

;;; State = `(list dirty-p dirty-ver dirty-dir guard-held applied-vers)`

(defun sqlmig-make-state (dirty-p dirty-ver dirty-dir guard-held applied-vers)
  (list (if dirty-p t nil)
        (nfix dirty-ver)
        (if (mandrill-formal-kernels::sqlmig-direction-valid-p dirty-dir)
            dirty-dir
            (mandrill-formal-kernels::sqlmig-dir-up))
        (if guard-held t nil)
        applied-vers))

(defun sqlmig-dirty-p      (st) (if (car st) t nil))
(defun sqlmig-dirty-ver    (st) (nfix (cadr st)))
(defun sqlmig-dirty-dir    (st) (caddr st))
(defun sqlmig-guard-held   (st) (if (cadddr st) t nil))
(defun sqlmig-applied-vers (st) (car (cddddr st)))

(defun sqlmig-initial-state ()
  (sqlmig-make-state nil 0 (mandrill-formal-kernels::sqlmig-dir-up) nil nil))

(defun sqlmig-remove-ver (ver vers)
  (cond
    ((endp vers) nil)
    ((equal (car vers) ver) (sqlmig-remove-ver ver (cdr vers)))
    (t (cons (car vers) (sqlmig-remove-ver ver (cdr vers))))))

(defun sqlmig-acquire-guard (st no-tx)
  (sqlmig-make-state (sqlmig-dirty-p st)
                     (sqlmig-dirty-ver st)
                     (sqlmig-dirty-dir st)
                     (if no-tx t (sqlmig-guard-held st))
                     (sqlmig-applied-vers st)))

(defun sqlmig-release-guard (st)
  (sqlmig-make-state (sqlmig-dirty-p st)
                     (sqlmig-dirty-ver st)
                     (sqlmig-dirty-dir st)
                     nil
                     (sqlmig-applied-vers st)))

(defun sqlmig-exec-body (st ver dir exit-channel)
  "Apply migration body outcome across all 5 Exit channels (`0..4`).
Returns `(list err-code post-body-st)` prior to guard finalizer release."
  (if (eql exit-channel (mandrill-formal-kernels::sqlmig-exit-succeed))
      (let ((new-vers
             (if (eql dir (mandrill-formal-kernels::sqlmig-dir-up))
                 (cons (nfix ver) (sqlmig-applied-vers st))
                 (sqlmig-remove-ver (nfix ver) (sqlmig-applied-vers st)))))
        (list (mandrill-formal-kernels::sqlcfg-err-ok)
              (sqlmig-make-state nil 0 (mandrill-formal-kernels::sqlmig-dir-up)
                                 (sqlmig-guard-held st)
                                 new-vers)))
      ;; Fail (1), Die (2), Interrupt (3), or Finalization (4): mark DirtyMigration(ver, dir)
      (list (mandrill-formal-kernels::sqlcfg-err-conflict)
            (sqlmig-make-state t (nfix ver) dir
                               (sqlmig-guard-held st)
                               (sqlmig-applied-vers st)))))

(defun sqlmig-run-step (st ver dir no-tx has-maint is-replica exit-channel)
  "Model of `SqlMigrator` executing one migration step with `no_tx` maintenance
guard bracket (`acquire -> body -> ensuring release`) across all 5 Exit channels."
  (let ((denial (mandrill-formal-kernels::sqlmig-step-denial-code
                 (sqlmig-dirty-p st) no-tx has-maint is-replica)))
    (cond
      ((not (eql denial (mandrill-formal-kernels::sqlcfg-err-ok)))
       (list denial st))
      ((or (not (mandrill-formal-kernels::sqlmig-direction-valid-p dir))
           (not (mandrill-formal-kernels::sqlmig-exit-channel-valid-p exit-channel)))
       (list (mandrill-formal-kernels::sqlcfg-err-protocol) st))
      (t
       (let* ((st-acquired (sqlmig-acquire-guard st no-tx))
              (body-res    (sqlmig-exec-body st-acquired ver dir exit-channel))
              (code        (car body-res))
              (st-body     (cadr body-res))
              (st-released (sqlmig-release-guard st-body)))
         (list code st-released))))))

(defun sqlmig-recover-step (st)
  "Explicit operator recovery clearing `DirtyMigration`."
  (sqlmig-make-state nil 0 (mandrill-formal-kernels::sqlmig-dir-up)
                     (sqlmig-guard-held st)
                     (sqlmig-applied-vers st)))

(defun sqlmig-trace-step (st ev)
  (cond
    ((and (consp ev) (equal (car ev) :step))
     (cadr (sqlmig-run-step st
                            (nth 1 ev) (nth 2 ev)
                            (nth 3 ev) (nth 4 ev)
                            (nth 5 ev) (nth 6 ev))))
    ((and (consp ev) (equal (car ev) :recover))
     (sqlmig-recover-step st))
    (t st)))

(defun sqlmig-run-trace (st events)
  (if (endp events)
      st
      (sqlmig-run-trace (sqlmig-trace-step st (car events)) (cdr events))))

(defthm sqlmig-can-execute-iff-denial-code-ok
  (iff (mandrill-formal-kernels::sqlmig-can-execute-step-p
        has-dirty no-tx has-maint is-replica)
       (equal (mandrill-formal-kernels::sqlmig-step-denial-code
               has-dirty no-tx has-maint is-replica)
              (mandrill-formal-kernels::sqlcfg-err-ok))))

(defthm sqlmig-guard-always-released-all-5-exit-channels
  (implies (and (not (sqlmig-guard-held st))
                (or (equal exit-channel (mandrill-formal-kernels::sqlmig-exit-succeed))
                    (equal exit-channel (mandrill-formal-kernels::sqlmig-exit-fail))
                    (equal exit-channel (mandrill-formal-kernels::sqlmig-exit-die))
                    (equal exit-channel (mandrill-formal-kernels::sqlmig-exit-interrupt))
                    (equal exit-channel (mandrill-formal-kernels::sqlmig-exit-finalization))))
           (equal (sqlmig-guard-held
                   (cadr (sqlmig-run-step st ver dir no-tx has-maint is-replica exit-channel)))
                  nil)))

(defthm sqlmig-guard-always-released-when-step-executes
  (implies (and (mandrill-formal-kernels::sqlmig-can-execute-step-p
                 (sqlmig-dirty-p st) no-tx has-maint is-replica)
                (mandrill-formal-kernels::sqlmig-direction-valid-p dir)
                (mandrill-formal-kernels::sqlmig-exit-channel-valid-p exit-channel))
           (equal (sqlmig-guard-held
                   (cadr (sqlmig-run-step st ver dir no-tx has-maint is-replica exit-channel)))
                  nil)))

(defthm sqlmig-no-tx-without-maintenance-blocked
  (implies (booleanp (sqlmig-dirty-p st))
           (equal (sqlmig-run-step st ver dir t nil nil exit-channel)
                  (list (mandrill-formal-kernels::sqlcfg-err-maintenance-required) st))))

(defthm sqlmig-replica-never-executes
  (implies (and (booleanp no-tx)
                (booleanp has-maint))
           (equal (sqlmig-run-step st ver dir no-tx has-maint t exit-channel)
                  (list (mandrill-formal-kernels::sqlcfg-err-replica-not-authoritative) st))))

(defthm sqlmig-dirty-blocks-up-and-down
  (implies (and (sqlmig-dirty-p st)
                (booleanp no-tx)
                (booleanp has-maint)
                (or (not no-tx) has-maint))
           (and (equal (sqlmig-run-step
                        st ver (mandrill-formal-kernels::sqlmig-dir-up)
                        no-tx has-maint nil exit-channel)
                       (list (mandrill-formal-kernels::sqlcfg-err-conflict) st))
                (equal (sqlmig-run-step
                        st ver (mandrill-formal-kernels::sqlmig-dir-down)
                        no-tx has-maint nil exit-channel)
                       (list (mandrill-formal-kernels::sqlcfg-err-conflict) st)))))

(defthm sqlmig-non-succeed-marks-dirty-version-and-dir
  (implies (and (mandrill-formal-kernels::sqlmig-can-execute-step-p
                 (sqlmig-dirty-p st) no-tx has-maint is-replica)
                (mandrill-formal-kernels::sqlmig-direction-valid-p dir)
                (or (equal exit-channel (mandrill-formal-kernels::sqlmig-exit-fail))
                    (equal exit-channel (mandrill-formal-kernels::sqlmig-exit-die))
                    (equal exit-channel (mandrill-formal-kernels::sqlmig-exit-interrupt))
                    (equal exit-channel (mandrill-formal-kernels::sqlmig-exit-finalization))))
           (let ((st1 (cadr (sqlmig-run-step st ver dir no-tx has-maint is-replica exit-channel))))
             (and (equal (sqlmig-dirty-p st1) t)
                  (equal (sqlmig-dirty-ver st1) (nfix ver))
                  (equal (sqlmig-dirty-dir st1) dir)
                  (equal (sqlmig-guard-held st1) nil)))))

(defthm sqlmig-recover-clears-dirty
  (let ((st1 (sqlmig-recover-step st)))
    (and (equal (sqlmig-dirty-p st1) nil)
         (equal (sqlmig-guard-held st1) (sqlmig-guard-held st))
         (mandrill-formal-kernels::sqlmig-can-execute-step-p
          (sqlmig-dirty-p st1) nil nil nil)
         (mandrill-formal-kernels::sqlmig-can-execute-step-p
          (sqlmig-dirty-p st1) t t nil))))

(defthm sqlmig-trace-step-preserves-guard-released
  (implies (not (sqlmig-guard-held st))
           (equal (sqlmig-guard-held (sqlmig-trace-step st ev)) nil)))

(defthm sqlmig-trace-guard-always-released
  (implies (not (sqlmig-guard-held st))
           (equal (sqlmig-guard-held (sqlmig-run-trace st events)) nil))
  :hints (("Goal" :in-theory (disable sqlmig-trace-step sqlmig-guard-held))))

(defthm sqlmig-initial-trace-guard-never-leaks
  (equal (sqlmig-guard-held (sqlmig-run-trace (sqlmig-initial-state) events))
         nil)
  :hints (("Goal"
           :use ((:instance sqlmig-trace-guard-always-released
                            (st (sqlmig-initial-state))
                            (events events)))
           :in-theory (disable sqlmig-trace-guard-always-released
                               sqlmig-run-trace
                               sqlmig-guard-held))))

;;; ===========================================================================
;;; Part 3: `SqlObservation` Non-Interference, Counter Conservation & Redaction
;;; ===========================================================================

(defun sqlobs-observe-effect (business-exit cleanup-ok observer-panicked-p)
  "Model of fault-isolated `SqlObservation` dispatch: observer panic/error is
recorded/suppressed separately and NEVER alters `business-exit` or `cleanup-ok`."
  (list business-exit
        cleanup-ok
        (if observer-panicked-p :observer-suppressed :observer-recorded)))

(defun sqlobs-result-business-exit (res) (car res))
(defun sqlobs-result-cleanup-ok    (res) (cadr res))

(defthm sqlobs-observer-panic-non-interference
  (and (equal (sqlobs-result-business-exit
               (sqlobs-observe-effect business-exit cleanup-ok observer-panicked-p))
              business-exit)
       (equal (sqlobs-result-cleanup-ok
               (sqlobs-observe-effect business-exit cleanup-ok observer-panicked-p))
              cleanup-ok)
       (equal (sqlobs-result-business-exit
               (sqlobs-observe-effect business-exit cleanup-ok t))
              (sqlobs-result-business-exit
               (sqlobs-observe-effect business-exit cleanup-ok nil)))
       (equal (sqlobs-result-cleanup-ok
               (sqlobs-observe-effect business-exit cleanup-ok t))
              (sqlobs-result-cleanup-ok
               (sqlobs-observe-effect business-exit cleanup-ok nil)))))

;;; Outcome counter state machine:
;;; State = `(list completed succeeded failed defected interrupted cleanup-failed)`

(defun sqlobs-make-counts (completed succeeded failed defected interrupted cleanup-failed)
  (list (nfix completed) (nfix succeeded) (nfix failed)
        (nfix defected) (nfix interrupted) (nfix cleanup-failed)))

(defun sqlobs-initial-counts ()
  (sqlobs-make-counts 0 0 0 0 0 0))

(defun sqlobs-c-completed      (st) (nfix (nth 0 st)))
(defun sqlobs-c-succeeded      (st) (nfix (nth 1 st)))
(defun sqlobs-c-failed         (st) (nfix (nth 2 st)))
(defun sqlobs-c-defected       (st) (nfix (nth 3 st)))
(defun sqlobs-c-interrupted    (st) (nfix (nth 4 st)))
(defun sqlobs-c-cleanup-failed (st) (nfix (nth 5 st)))

(defun sqlobs-counts-state-conserved-p (st)
  (mandrill-formal-kernels::sqlobs-counts-conserved-p
   (sqlobs-c-completed st)
   (sqlobs-c-succeeded st)
   (sqlobs-c-failed st)
   (sqlobs-c-defected st)
   (sqlobs-c-interrupted st)
   (sqlobs-c-cleanup-failed st)))

(defun sqlobs-record-completion (st exit-ch cleanup-failed-p)
  (let ((cf (+ (sqlobs-c-cleanup-failed st) (if cleanup-failed-p 1 0))))
    (cond
      ((eql exit-ch (mandrill-formal-kernels::sqlmig-exit-succeed))
       (sqlobs-make-counts (+ 1 (sqlobs-c-completed st))
                           (+ 1 (sqlobs-c-succeeded st))
                           (sqlobs-c-failed st)
                           (sqlobs-c-defected st)
                           (sqlobs-c-interrupted st)
                           cf))
      ((eql exit-ch (mandrill-formal-kernels::sqlmig-exit-fail))
       (sqlobs-make-counts (+ 1 (sqlobs-c-completed st))
                           (sqlobs-c-succeeded st)
                           (+ 1 (sqlobs-c-failed st))
                           (sqlobs-c-defected st)
                           (sqlobs-c-interrupted st)
                           cf))
      ((eql exit-ch (mandrill-formal-kernels::sqlmig-exit-die))
       (sqlobs-make-counts (+ 1 (sqlobs-c-completed st))
                           (sqlobs-c-succeeded st)
                           (sqlobs-c-failed st)
                           (+ 1 (sqlobs-c-defected st))
                           (sqlobs-c-interrupted st)
                           cf))
      ((eql exit-ch (mandrill-formal-kernels::sqlmig-exit-interrupt))
       (sqlobs-make-counts (+ 1 (sqlobs-c-completed st))
                           (sqlobs-c-succeeded st)
                           (sqlobs-c-failed st)
                           (sqlobs-c-defected st)
                           (+ 1 (sqlobs-c-interrupted st))
                           cf))
      (t st))))

(defun sqlobs-run-counts-trace (st events)
  (if (endp events)
      st
      (sqlobs-run-counts-trace
       (if (consp (car events))
           (sqlobs-record-completion st (car (car events)) (cdr (car events)))
           st)
       (cdr events))))

(local
 (defthm sqlobs-c-of-make-counts
   (and (equal (sqlobs-c-completed (sqlobs-make-counts c s f d i cf)) (nfix c))
        (equal (sqlobs-c-succeeded (sqlobs-make-counts c s f d i cf)) (nfix s))
        (equal (sqlobs-c-failed (sqlobs-make-counts c s f d i cf)) (nfix f))
        (equal (sqlobs-c-defected (sqlobs-make-counts c s f d i cf)) (nfix d))
        (equal (sqlobs-c-interrupted (sqlobs-make-counts c s f d i cf)) (nfix i))
        (equal (sqlobs-c-cleanup-failed (sqlobs-make-counts c s f d i cf)) (nfix cf)))))

(defthm sqlobs-initial-counts-conserved
  (sqlobs-counts-state-conserved-p (sqlobs-initial-counts)))

(defthm sqlobs-step-preserves-counts-conserved
  (implies (sqlobs-counts-state-conserved-p st)
           (sqlobs-counts-state-conserved-p
            (sqlobs-record-completion st exit-ch cleanup-failed-p)))
  :hints (("Goal" :in-theory (disable sqlobs-make-counts
                                      sqlobs-c-completed
                                      sqlobs-c-succeeded
                                      sqlobs-c-failed
                                      sqlobs-c-defected
                                      sqlobs-c-interrupted
                                      sqlobs-c-cleanup-failed))))

(defthm sqlobs-trace-preserves-counts-conserved
  (implies (sqlobs-counts-state-conserved-p st)
           (sqlobs-counts-state-conserved-p
            (sqlobs-run-counts-trace st events)))
  :hints (("Goal" :in-theory (disable sqlobs-record-completion
                                      sqlobs-counts-state-conserved-p))))

(defthm sqlobs-initial-trace-counts-conserved
  (sqlobs-counts-state-conserved-p
   (sqlobs-run-counts-trace (sqlobs-initial-counts) events))
  :hints (("Goal"
           :use ((:instance sqlobs-trace-preserves-counts-conserved
                            (st (sqlobs-initial-counts))
                            (events events)))
           :in-theory (disable sqlobs-trace-preserves-counts-conserved
                               sqlobs-run-counts-trace
                               sqlobs-counts-state-conserved-p))))

(defthm sqlobs-record-redacted-enforces-all-three-absent
  (iff (mandrill-formal-kernels::sqlobs-record-redacted-p
        contains-sql-text contains-params contains-conn-str)
       (and (equal contains-sql-text nil)
            (equal contains-params nil)
            (equal contains-conn-str nil))))

(defthm sqlobs-redaction-rejects-any-sensitive-field
  (and (equal (mandrill-formal-kernels::sqlobs-record-redacted-p t p c) nil)
       (equal (mandrill-formal-kernels::sqlobs-record-redacted-p s t c) nil)
       (equal (mandrill-formal-kernels::sqlobs-record-redacted-p s p t) nil)))

(defthm sqlobs-all-9-operations-valid-and-bounded
  (and (mandrill-formal-kernels::sqlobs-operation-valid-p
        (mandrill-formal-kernels::sqlobs-op-execute))
       (mandrill-formal-kernels::sqlobs-operation-valid-p
        (mandrill-formal-kernels::sqlobs-op-query))
       (mandrill-formal-kernels::sqlobs-operation-valid-p
        (mandrill-formal-kernels::sqlobs-op-first))
       (mandrill-formal-kernels::sqlobs-operation-valid-p
        (mandrill-formal-kernels::sqlobs-op-scalar))
       (mandrill-formal-kernels::sqlobs-operation-valid-p
        (mandrill-formal-kernels::sqlobs-op-fold))
       (mandrill-formal-kernels::sqlobs-operation-valid-p
        (mandrill-formal-kernels::sqlobs-op-batch))
       (mandrill-formal-kernels::sqlobs-operation-valid-p
        (mandrill-formal-kernels::sqlobs-op-transaction))
       (mandrill-formal-kernels::sqlobs-operation-valid-p
        (mandrill-formal-kernels::sqlobs-op-savepoint))
       (mandrill-formal-kernels::sqlobs-operation-valid-p
        (mandrill-formal-kernels::sqlobs-op-migration))
       (not (mandrill-formal-kernels::sqlobs-operation-valid-p 9))))

;;; ===========================================================================
;;; Part 4: `NativeCursor` Linearity & `RowLimit` Inductive State Machine
;;; ===========================================================================

;;; State = `(list open-cursors yielded-count max-rows tx-settled pool-closed)`

(defun sqlcur-make-state (open-cursors yielded-count max-rows tx-settled pool-closed)
  (list (nfix open-cursors)
        (nfix yielded-count)
        (nfix max-rows)
        (if tx-settled t nil)
        (if pool-closed t nil)))

(defun sqlcur-open-cursors  (st) (nfix (nth 0 st)))
(defun sqlcur-yielded-count (st) (nfix (nth 1 st)))
(defun sqlcur-max-rows      (st) (nfix (nth 2 st)))
(defun sqlcur-tx-settled    (st) (if (nth 3 st) t nil))
(defun sqlcur-pool-closed   (st) (if (nth 4 st) t nil))

(defun sqlcur-initial-state (max-rows)
  (sqlcur-make-state 0 0 (nfix max-rows) nil nil))

(defun sqlcur-open-step (st)
  (if (or (sqlcur-tx-settled st) (sqlcur-pool-closed st))
      (list (mandrill-formal-kernels::sqlcfg-err-protocol) st)
      (list (mandrill-formal-kernels::sqlcfg-err-ok)
            (sqlcur-make-state (+ 1 (sqlcur-open-cursors st))
                               (sqlcur-yielded-count st)
                               (sqlcur-max-rows st)
                               (sqlcur-tx-settled st)
                               (sqlcur-pool-closed st)))))

(defun sqlcur-next-step (st)
  (cond
    ((or (sqlcur-tx-settled st)
         (sqlcur-pool-closed st)
         (eql (sqlcur-open-cursors st) 0))
     (list (mandrill-formal-kernels::sqlcfg-err-protocol) st))
    ((mandrill-formal-kernels::sqlcur-row-step-allowed-p
      (sqlcur-yielded-count st) (sqlcur-max-rows st))
     (list (mandrill-formal-kernels::sqlcfg-err-ok)
           (sqlcur-make-state (sqlcur-open-cursors st)
                              (+ 1 (sqlcur-yielded-count st))
                              (sqlcur-max-rows st)
                              (sqlcur-tx-settled st)
                              (sqlcur-pool-closed st))))
    (t
     (list (mandrill-formal-kernels::sqlcfg-err-row-limit) st))))

(defun sqlcur-close-step (st)
  (if (> (sqlcur-open-cursors st) 0)
      (list (mandrill-formal-kernels::sqlcfg-err-ok)
            (sqlcur-make-state (- (sqlcur-open-cursors st) 1)
                               (sqlcur-yielded-count st)
                               (sqlcur-max-rows st)
                               (sqlcur-tx-settled st)
                               (sqlcur-pool-closed st)))
      (list (mandrill-formal-kernels::sqlcfg-err-protocol) st)))

(defun sqlcur-tx-settle-step (st)
  (if (mandrill-formal-kernels::sqlcur-can-settle-tx-p (sqlcur-open-cursors st))
      (list (mandrill-formal-kernels::sqlcfg-err-ok)
            (sqlcur-make-state 0
                               (sqlcur-yielded-count st)
                               (sqlcur-max-rows st)
                               t
                               (sqlcur-pool-closed st)))
      (list (mandrill-formal-kernels::sqlcfg-err-conflict) st)))

(defun sqlcur-pool-close-step (st)
  (if (mandrill-formal-kernels::sqlcur-can-close-pool-p (sqlcur-open-cursors st))
      (list (mandrill-formal-kernels::sqlcfg-err-ok)
            (sqlcur-make-state 0
                               (sqlcur-yielded-count st)
                               (sqlcur-max-rows st)
                               (sqlcur-tx-settled st)
                               t))
      (list (mandrill-formal-kernels::sqlcfg-err-conflict) st)))

(defun sqlcur-force-close-shutdown-step (st)
  (sqlcur-make-state 0
                     (sqlcur-yielded-count st)
                     (sqlcur-max-rows st)
                     t
                     t))

(defun sqlcur-trace-step (st ev)
  (cond
    ((equal ev :open)       (cadr (sqlcur-open-step st)))
    ((equal ev :next)       (cadr (sqlcur-next-step st)))
    ((equal ev :close)      (cadr (sqlcur-close-step st)))
    ((equal ev :tx-settle)  (cadr (sqlcur-tx-settle-step st)))
    ((equal ev :pool-close) (cadr (sqlcur-pool-close-step st)))
    ((equal ev :shutdown)   (sqlcur-force-close-shutdown-step st))
    (t st)))

(defun sqlcur-run-trace (st events)
  (if (endp events)
      st
      (sqlcur-run-trace (sqlcur-trace-step st (car events)) (cdr events))))

(defun sqlcur-linearity-inv-p (st)
  (implies (or (sqlcur-tx-settled st) (sqlcur-pool-closed st))
           (equal (sqlcur-open-cursors st) 0)))

(defun sqlcur-row-limit-inv-p (st)
  (implies (posp (sqlcur-max-rows st))
           (<= (sqlcur-yielded-count st) (sqlcur-max-rows st))))

(defthm sqlcur-tx-settle-rejected-while-cursor-open
  (implies (> (sqlcur-open-cursors st) 0)
           (equal (sqlcur-tx-settle-step st)
                  (list (mandrill-formal-kernels::sqlcfg-err-conflict) st))))

(defthm sqlcur-pool-close-rejected-while-cursor-open
  (implies (> (sqlcur-open-cursors st) 0)
           (equal (sqlcur-pool-close-step st)
                  (list (mandrill-formal-kernels::sqlcfg-err-conflict) st))))

(defthm sqlcur-close-before-settle-and-pool-close-succeeds
  (let* ((s0 (sqlcur-initial-state max-rows))
         (r1 (sqlcur-open-step s0))
         (s1 (cadr r1))
         (r2 (sqlcur-close-step s1))
         (s2 (cadr r2))
         (r3 (sqlcur-tx-settle-step s2))
         (s3 (cadr r3))
         (r4 (sqlcur-pool-close-step s3))
         (s4 (cadr r4)))
    (and (equal (car r1) (mandrill-formal-kernels::sqlcfg-err-ok))
         (equal (car r2) (mandrill-formal-kernels::sqlcfg-err-ok))
         (equal (car r3) (mandrill-formal-kernels::sqlcfg-err-ok))
         (equal (car r4) (mandrill-formal-kernels::sqlcfg-err-ok))
         (equal (sqlcur-open-cursors s4) 0)
         (equal (sqlcur-tx-settled s4) t)
         (equal (sqlcur-pool-closed s4) t))))

(defthm sqlcur-shutdown-leaves-zero-open-cursors
  (let ((s1 (sqlcur-force-close-shutdown-step st)))
    (and (equal (sqlcur-open-cursors s1) 0)
         (equal (sqlcur-tx-settled s1) t)
         (equal (sqlcur-pool-closed s1) t))))

(defthm sqlcur-trace-step-preserves-linearity
  (implies (sqlcur-linearity-inv-p st)
           (sqlcur-linearity-inv-p (sqlcur-trace-step st ev))))

(defthm sqlcur-trace-preserves-linearity
  (implies (sqlcur-linearity-inv-p st)
           (sqlcur-linearity-inv-p (sqlcur-run-trace st events)))
  :hints (("Goal" :in-theory (disable sqlcur-trace-step sqlcur-linearity-inv-p))))

(defthm sqlcur-initial-trace-zero-dangling-cursors-when-settled-or-closed
  (let ((sf (sqlcur-run-trace (sqlcur-initial-state max-rows) events)))
    (implies (or (sqlcur-tx-settled sf) (sqlcur-pool-closed sf))
             (equal (sqlcur-open-cursors sf) 0)))
  :hints (("Goal"
           :use ((:instance sqlcur-trace-preserves-linearity
                            (st (sqlcur-initial-state max-rows))
                            (events events)))
           :in-theory (disable sqlcur-trace-preserves-linearity
                               sqlcur-run-trace))))

(defthm sqlcur-trace-step-preserves-max-rows
  (equal (sqlcur-max-rows (sqlcur-trace-step st ev))
         (sqlcur-max-rows st)))

(defthm sqlcur-trace-preserves-max-rows
  (equal (sqlcur-max-rows (sqlcur-run-trace st events))
         (sqlcur-max-rows st))
  :hints (("Goal" :in-theory (disable sqlcur-trace-step sqlcur-max-rows))))

(defthm sqlcur-trace-step-preserves-row-limit
  (implies (sqlcur-row-limit-inv-p st)
           (sqlcur-row-limit-inv-p (sqlcur-trace-step st ev))))

(defthm sqlcur-trace-preserves-row-limit
  (implies (sqlcur-row-limit-inv-p st)
           (sqlcur-row-limit-inv-p (sqlcur-run-trace st events)))
  :hints (("Goal" :in-theory (disable sqlcur-trace-step sqlcur-row-limit-inv-p))))

(defthm sqlcur-initial-trace-never-exceeds-row-limit
  (implies (posp max-rows)
           (<= (sqlcur-yielded-count
                (sqlcur-run-trace (sqlcur-initial-state max-rows) events))
               max-rows))
  :hints (("Goal"
           :use ((:instance sqlcur-trace-preserves-row-limit
                            (st (sqlcur-initial-state max-rows))
                            (events events))
                 (:instance sqlcur-trace-preserves-max-rows
                            (st (sqlcur-initial-state max-rows))
                            (events events)))
           :in-theory (disable sqlcur-trace-preserves-row-limit
                               sqlcur-trace-preserves-max-rows
                               sqlcur-run-trace))))

(defthm sqlcur-max-rows-plus-one-always-returns-row-limit
  (implies (and (posp (sqlcur-max-rows st))
                (> (sqlcur-open-cursors st) 0)
                (not (sqlcur-tx-settled st))
                (not (sqlcur-pool-closed st))
                (equal (sqlcur-yielded-count st) (sqlcur-max-rows st)))
           (let ((res (sqlcur-next-step st)))
             (and (equal (car res) (mandrill-formal-kernels::sqlcfg-err-row-limit))
                  (equal (sqlcur-yielded-count (cadr res))
                         (sqlcur-max-rows st))))))

(defthm sqlcur-unbounded-max-rows-zero-allows-any-nat
  (implies (natp rows-yielded)
           (equal (mandrill-formal-kernels::sqlcur-row-step-allowed-p rows-yielded 0)
                  t)))

;;; ===========================================================================
;;; Part 5: Error-Mapping Pairwise Distinctness & Non-Collapse Proofs
;;; ===========================================================================

(defthm sqlcfg-error-tag-canonical-values
  (and (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code 0) 0)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code 1) 1)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code 2) 2)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code 3) 3)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code 4) 4)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code 5) 5)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code 6) 6)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code 7) 7)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code 8) 8)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :ok) 0)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :row-limit) 1)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :maintenance-required) 2)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :replica-not-authoritative) 3)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :commit-outcome-unknown) 4)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :conflict) 5)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :configuration) 6)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :memory) 7)
       (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :protocol) 8)))

(defthm sqlcfg-critical-error-codes-pairwise-distinct
  (let ((e-row   (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :row-limit))
        (e-maint (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :maintenance-required))
        (e-rep   (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :replica-not-authoritative))
        (e-unk   (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :commit-outcome-unknown))
        (e-conf  (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :conflict))
        (e-proto (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code :protocol)))
    (and (not (equal e-row e-maint))
         (not (equal e-row e-rep))
         (not (equal e-row e-unk))
         (not (equal e-row e-conf))
         (not (equal e-row e-proto))
         (not (equal e-maint e-rep))
         (not (equal e-maint e-unk))
         (not (equal e-maint e-conf))
         (not (equal e-maint e-proto))
         (not (equal e-rep e-unk))
         (not (equal e-rep e-conf))
         (not (equal e-rep e-proto))
         (not (equal e-unk e-conf))
         (not (equal e-unk e-proto))
         (not (equal e-conf e-proto)))))

(defthm sqlcfg-error-tag-injective-on-0-through-8
  (implies (and (natp t1) (<= t1 8)
                (natp t2) (<= t2 8)
                (not (equal t1 t2)))
           (not (equal (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code t1)
                       (mandrill-formal-kernels::sqlcfg-error-tag-distinct-code t2)))))

;;; ===========================================================================
;;; Part 6: Busy-Timeout Explicit Zero & Batch Statements Validation Proofs
;;; ===========================================================================

(defthm sqlcfg-busy-timeout-zero-accepted
  (and (equal (mandrill-formal-kernels::sqlcfg-busy-timeout-valid-p 0) t)
       (iff (mandrill-formal-kernels::sqlcfg-busy-timeout-valid-p ms)
            (natp ms))
       (equal (mandrill-formal-kernels::sqlcfg-busy-timeout-valid-p -1) nil)))

(defthm sqlcfg-batch-rejects-empty
  (and (equal (mandrill-formal-kernels::sqlcfg-batch-statements-valid-p nil) nil)
       (equal (mandrill-formal-kernels::sqlcfg-batch-statements-valid-p (list "")) nil)
       (equal (mandrill-formal-kernels::sqlcfg-batch-statements-valid-p (list "SELECT 1" "")) nil)
       (equal (mandrill-formal-kernels::sqlcfg-batch-statements-valid-p (list "SELECT 1")) t)
       (implies (not (consp stmts))
                (equal (mandrill-formal-kernels::sqlcfg-batch-statements-valid-p stmts)
                       nil))))
