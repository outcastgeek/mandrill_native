;;;; cl/formal/models/security-policy-proofs.lisp
;;;;
;;;; Domain 3 Inductive Proofs over `cl/formal/kernels/acl-kernel.lisp`
;;;; (Pyramid 2.0 `ACLHelper` lineage evaluation, `DENY_ALL`, child-overrides-parent,
;;;; `principals-allowed-by-permission` exact boundary law, & `ISecurityPolicy`
;;;; TOCTOU fail-closed decision kernel).
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/acl-kernel")
(include-book "std/lists/top" :dir :system)

;;; ===========================================================================
;;; Mandatory Domain 3 Theorems 1–4 (ACL Default-Deny, Precedence, DENY_ALL, Wildcard)
;;; ===========================================================================

;; Theorem 1: Empty lineage or unmatched lineage ALWAYS defaults to `:denied`.
(defthm acl-default-deny
  (and (equal (mandrill-formal-kernels::acl-permits-lineage nil principals perm)
              :denied)
       (implies (null (mandrill-formal-kernels::eval-acl-lineage-opt lineage principals perm))
                (equal (mandrill-formal-kernels::acl-permits-lineage lineage principals perm)
                       :denied))))

;; Theorem 2: Any decisive child ACL entry strictly overrides parent lineage.
(defthm acl-child-overrides-parent
  (implies (mandrill-formal-kernels::eval-acl-list-opt child-aces principals perm)
           (equal (mandrill-formal-kernels::acl-permits-lineage
                   (cons child-aces parent-lineage) principals perm)
                  (mandrill-formal-kernels::eval-acl-list-opt
                   child-aces principals perm))))

;; Theorem 3: Leading `(:deny :everyone :all)` (Pyramid `DENY_ALL`) is non-bypassable.
(defthm acl-deny-all-non-bypassable
  (equal (mandrill-formal-kernels::acl-permits-lineage
          (cons (cons (mandrill-formal-kernels::make-acl-ace :deny :everyone :all)
                      rest-child)
                parent-lineage)
          principals
          perm)
         :denied))

;; Theorem 4: `:all` wildcard matches every permission string identically to `(:perm . perm)`.
(defthm acl-permission-wildcard-monotonicity
  (implies (stringp perm)
           (and (equal (mandrill-formal-kernels::ace-perm-matches-p :all perm) t)
                (equal (mandrill-formal-kernels::ace-perm-matches-p (cons :perm perm) perm) t)
                (equal (mandrill-formal-kernels::ace-perm-matches-p :all perm)
                       (mandrill-formal-kernels::ace-perm-matches-p (cons :perm perm) perm)))))

;;; ===========================================================================
;;; Theorem 5: `principals-allowed-by-permission-exact-law`
;;;
;;; Formalizes Pyramid's exact single-principal equivalence AND the exact
;;; boundary condition where `(:deny specific)` precedes `(:allow :everyone)`.
;;; ===========================================================================

(defun allowed-set-permits-p (p allowed)
  "Principal P is permitted by ALLOWED iff P or `:everyone` is in ALLOWED."
  (declare (xargs :guard (true-listp allowed)))
  (if (or (member-equal p allowed)
          (member-equal :everyone allowed))
      t
    nil))

(defun aces-have-allow-everyone-p (aces perm)
  (declare (xargs :guard (and (mandrill-formal-kernels::acl-ace-list-p aces)
                              (stringp perm))))
  (if (atom aces)
      nil
    (let* ((ace  (car aces))
           (act  (nth 0 ace))
           (prin (nth 1 ace))
           (apm  (nth 2 ace)))
      (or (and (eq act :allow)
               (eq prin :everyone)
               (mandrill-formal-kernels::ace-perm-matches-p apm perm))
          (aces-have-allow-everyone-p (cdr aces) perm)))))

(defun lineage-has-allow-everyone-p (lineage perm)
  (declare (xargs :guard (and (mandrill-formal-kernels::acl-lineage-p lineage)
                              (stringp perm))))
  (if (atom lineage)
      nil
    (or (aces-have-allow-everyone-p (car lineage) perm)
        (lineage-has-allow-everyone-p (cdr lineage) perm))))

(local
 (defthm member-principal-add-unique
   (iff (member-equal x (mandrill-formal-kernels::principal-add-unique p xs))
        (or (equal x p) (member-equal x xs)))))

(local
 (defthm member-principal-remove-all
   (iff (member-equal x (mandrill-formal-kernels::principal-remove-all target xs))
        (and (not (equal x target)) (member-equal x xs)))))

(local
 (defthm reverse-ace-list-acc-is-append-rev
   (equal (mandrill-formal-kernels::reverse-ace-list-acc xs acc)
          (append (acl2::rev xs) acc))))

(local
 (defthm reverse-lineage-acc-is-append-rev
   (equal (mandrill-formal-kernels::reverse-lineage-acc xs acc)
          (append (acl2::rev xs) acc))))

(local
 (defthm apply-aces-for-allowed-append
   (equal (mandrill-formal-kernels::apply-aces-for-allowed (append a b) perm allowed)
          (mandrill-formal-kernels::apply-aces-for-allowed
           b perm
           (mandrill-formal-kernels::apply-aces-for-allowed a perm allowed)))))

(local
 (defthm apply-lineage-for-allowed-append
   (equal (mandrill-formal-kernels::apply-lineage-for-allowed (append a b) perm allowed)
          (mandrill-formal-kernels::apply-lineage-for-allowed
           b perm
           (mandrill-formal-kernels::apply-lineage-for-allowed a perm allowed)))))

(local
 (defthm apply-aces-no-everyone-preserves-not-member-everyone
   (implies (and (not (aces-have-allow-everyone-p aces perm))
                 (not (member-equal :everyone allowed)))
            (not (member-equal :everyone
                               (mandrill-formal-kernels::apply-aces-for-allowed
                                (acl2::rev aces) perm allowed))))))

(local
 (defthm apply-aces-single-principal-exact-when-no-allow-everyone
   (implies (and (not (aces-have-allow-everyone-p aces perm))
                 (not (member-equal :everyone allowed)))
            (iff (member-equal p
                               (mandrill-formal-kernels::apply-aces-for-allowed
                                (acl2::rev aces) perm allowed))
                 (let ((dec (mandrill-formal-kernels::eval-acl-list-opt aces (list p) perm)))
                   (if dec
                       (equal dec :allowed)
                     (member-equal p allowed)))))))

(local
 (defthm apply-lineage-no-everyone-preserves-not-member-everyone
   (implies (and (not (lineage-has-allow-everyone-p lineage perm))
                 (not (member-equal :everyone allowed)))
            (not (member-equal :everyone
                               (mandrill-formal-kernels::apply-lineage-for-allowed
                                (acl2::rev lineage) perm allowed))))))

(local
 (defthm apply-lineage-single-principal-exact-when-no-allow-everyone
   (implies (and (not (lineage-has-allow-everyone-p lineage perm))
                 (not (member-equal :everyone allowed)))
            (iff (member-equal p
                               (mandrill-formal-kernels::apply-lineage-for-allowed
                                (acl2::rev lineage) perm allowed))
                 (let ((dec (mandrill-formal-kernels::eval-acl-lineage-opt lineage (list p) perm)))
                   (if dec
                       (equal dec :allowed)
                     (member-equal p allowed)))))
   :hints (("Goal" :induct (mandrill-formal-kernels::eval-acl-lineage-opt lineage (list p) perm)))))

;; Theorem 5A: Exact single-principal equivalence under Pyramid's documented
;; no-allow-everyone-shadowed condition.
(defthm principals-allowed-by-permission-exact-law
  (implies (not (lineage-has-allow-everyone-p lineage perm))
           (iff (member-equal p
                              (mandrill-formal-kernels::principals-allowed-by-permission-lineage
                               lineage perm))
                (equal (mandrill-formal-kernels::acl-permits-lineage lineage (list p) perm)
                       :allowed)))
  :hints (("Goal" :use ((:instance apply-lineage-single-principal-exact-when-no-allow-everyone
                                   (allowed nil)))
                  :in-theory (disable apply-lineage-single-principal-exact-when-no-allow-everyone))))

;; Theorem 5B: Explicit machine-checked witness of Pyramid's documented wildcard
;; boundary: `(:deny (:role . "admin") (:perm . "edit"))` before
;; `(:allow :everyone (:perm . "edit"))` denies `(:role . "admin")` under
;; `acl-permits-lineage` while `principals-allowed-by-permission-lineage` retains `:everyone`.
(defthm principals-allowed-wildcard-shadowing-boundary-witness
  (let* ((lineage (list (list (mandrill-formal-kernels::make-acl-ace
                               :deny '(:role . "admin") '(:perm . "edit"))
                              (mandrill-formal-kernels::make-acl-ace
                               :allow :everyone '(:perm . "edit")))))
         (admin   '(:role . "admin")))
    (and (equal (mandrill-formal-kernels::acl-permits-lineage lineage (list admin) "edit")
                :denied)
         (member-equal :everyone
                       (mandrill-formal-kernels::principals-allowed-by-permission-lineage
                        lineage "edit")))))

;;; ===========================================================================
;;; Theorem 6: `security-policy-toctou-and-auth-fail-closed`
;;; ===========================================================================

(defthm security-policy-toctou-and-auth-fail-closed
  (implies (and (stringp perm)
                (stringp anonymous-sentinel)
                (not (equal perm anonymous-sentinel)))
           (and
            ;; Empty permission ALWAYS yields :denied
            (implies (equal perm "")
                     (equal (mandrill-formal-kernels::policy-permits-decision
                             perm anonymous-sentinel has-cred auth-ok db-status
                             acl-lineage base-principals)
                            :denied))
            ;; Stale policy_revision TOCTOU conflict ALWAYS yields :http-409-conflict (NEVER :allowed)
            (implies (and (not (equal perm ""))
                          has-cred auth-ok
                          (eq db-status :conflict))
                     (and (equal (mandrill-formal-kernels::policy-permits-decision
                                  perm anonymous-sentinel has-cred auth-ok db-status
                                  acl-lineage base-principals)
                                 :http-409-conflict)
                          (not (equal (mandrill-formal-kernels::policy-permits-decision
                                       perm anonymous-sentinel has-cred auth-ok db-status
                                       acl-lineage base-principals)
                                      :allowed))))
            ;; Live DB :unauthorized ALWAYS yields :denied
            (implies (and (not (equal perm ""))
                          has-cred auth-ok
                          (eq db-status :unauthorized))
                     (equal (mandrill-formal-kernels::policy-permits-decision
                             perm anonymous-sentinel has-cred auth-ok db-status
                             acl-lineage base-principals)
                            :denied))
            ;; Live DB :forbidden falls back strictly to ACL WITHOUT injecting (:perm . perm)
            (implies (and (not (equal perm ""))
                          has-cred auth-ok
                          (eq db-status :forbidden))
                     (equal (mandrill-formal-kernels::policy-permits-decision
                             perm anonymous-sentinel has-cred auth-ok db-status
                             acl-lineage base-principals)
                            (mandrill-formal-kernels::acl-permits-lineage
                             acl-lineage base-principals perm))))))
