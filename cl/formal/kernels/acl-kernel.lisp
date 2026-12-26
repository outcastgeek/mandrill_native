;;;; cl/formal/kernels/acl-kernel.lisp
;;;;
;;;; Domain 3: Guard-verified pure ANSI-CL Pyramid 2.0 `ACLHelper` &
;;;; `ISecurityPolicy` decision kernel.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; executed directly in SBCL by `cl/mer/security.lisp` via thin Coalton adapters.

(in-package "MANDRILL-FORMAL-KERNELS")

(defun acl-action-p (x)
  (declare (xargs :guard t :verify-guards t))
  (or (eq x :allow) (eq x :deny)))

(defun acl-principal-p (x)
  (declare (xargs :guard t :verify-guards t))
  (cond ((or (eq x :everyone) (eq x :authenticated)) t)
        ((and (consp x) (stringp (cdr x)))
         (if (member-equal (car x) '(:user :role :perm)) t nil))
        (t nil)))

(defun acl-principal-list-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (acl-principal-p (car xs))
         (acl-principal-list-p (cdr xs)))))

(defun acl-perm-p (x)
  (declare (xargs :guard t :verify-guards t))
  (cond ((eq x :all) t)
        ((and (consp x) (eq (car x) :perm) (stringp (cdr x))) t)
        (t nil)))

(defun acl-ace-p (x)
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp x)
       (equal (len x) 3)
       (acl-action-p (nth 0 x))
       (acl-principal-p (nth 1 x))
       (acl-perm-p (nth 2 x))))

(defun acl-ace-list-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (acl-ace-p (car xs))
         (acl-ace-list-p (cdr xs)))))

(defun acl-lineage-p (lineage)
  (declare (xargs :guard t :verify-guards t))
  (if (atom lineage)
      (null lineage)
    (and (acl-ace-list-p (car lineage))
         (acl-lineage-p (cdr lineage)))))

(defun make-acl-ace (action principal perm)
  (declare (xargs :guard (and (acl-action-p action)
                              (acl-principal-p principal)
                              (acl-perm-p perm))
                  :verify-guards t))
  (list action principal perm))

(defun ace-perm-matches-p (ace-perm perm)
  (declare (xargs :guard (and (acl-perm-p ace-perm) (stringp perm))
                  :verify-guards t))
  (if (eq ace-perm :all)
      t
    (equal (cdr ace-perm) perm)))

(defun ace-principal-matches-p (ace-prin principals)
  (declare (xargs :guard (and (acl-principal-p ace-prin)
                              (acl-principal-list-p principals))
                  :verify-guards t))
  (if (eq ace-prin :everyone)
      t
    (if (member-equal ace-prin principals) t nil)))

(defun eval-acl-list-opt (aces principals perm)
  "Evaluate a single node's ACE list in declaration order, returning `:allowed`, `:denied`, or `nil`."
  (declare (xargs :guard (and (acl-ace-list-p aces)
                              (acl-principal-list-p principals)
                              (stringp perm))
                  :measure (len aces)
                  :verify-guards t))
  (if (atom aces)
      nil
    (let* ((ace  (car aces))
           (act  (nth 0 ace))
           (prin (nth 1 ace))
           (apm  (nth 2 ace)))
      (if (and (ace-perm-matches-p apm perm)
               (ace-principal-matches-p prin principals))
          (if (eq act :allow) :allowed :denied)
        (eval-acl-list-opt (cdr aces) principals perm)))))

(defun eval-acl-lineage-opt (lineage principals perm)
  "Walk child-to-root ACL lineage, returning first matching decision or `nil`."
  (declare (xargs :guard (and (acl-lineage-p lineage)
                              (acl-principal-list-p principals)
                              (stringp perm))
                  :measure (len lineage)
                  :verify-guards t))
  (if (atom lineage)
      nil
    (let ((dec (eval-acl-list-opt (car lineage) principals perm)))
      (if dec
          dec
        (eval-acl-lineage-opt (cdr lineage) principals perm)))))

(defun acl-permits-list (aces principals perm)
  (declare (xargs :guard (and (acl-ace-list-p aces)
                              (acl-principal-list-p principals)
                              (stringp perm))
                  :verify-guards t))
  (let ((dec (eval-acl-list-opt aces principals perm)))
    (if dec dec :denied)))

(defun acl-permits-lineage (lineage principals perm)
  (declare (xargs :guard (and (acl-lineage-p lineage)
                              (acl-principal-list-p principals)
                              (stringp perm))
                  :verify-guards t))
  (let ((dec (eval-acl-lineage-opt lineage principals perm)))
    (if dec dec :denied)))

;;; Principals Allowed By Permission (Root-to-Child Reversed ACE Walk) --------

(defun principal-add-unique (p xs)
  (declare (xargs :guard (and (acl-principal-p p) (acl-principal-list-p xs))
                  :verify-guards t))
  (if (member-equal p xs) xs (cons p xs)))

(defun principal-remove-all (target xs)
  (declare (xargs :guard (and (acl-principal-p target) (acl-principal-list-p xs))
                  :measure (len xs)
                  :verify-guards t))
  (if (atom xs)
      nil
    (if (equal (car xs) target)
        (principal-remove-all target (cdr xs))
      (cons (car xs) (principal-remove-all target (cdr xs))))))

(local
 (defthm acl-principal-list-p-of-principal-add-unique
   (implies (and (acl-principal-p p) (acl-principal-list-p xs))
            (acl-principal-list-p (principal-add-unique p xs)))))

(local
 (defthm acl-principal-list-p-of-principal-remove-all
   (implies (acl-principal-list-p xs)
            (acl-principal-list-p (principal-remove-all target xs)))))

(defun apply-aces-for-allowed (rev-aces perm allowed)
  (declare (xargs :guard (and (acl-ace-list-p rev-aces)
                              (stringp perm)
                              (acl-principal-list-p allowed))
                  :measure (len rev-aces)
                  :verify-guards t))
  (if (atom rev-aces)
      allowed
    (let* ((ace  (car rev-aces))
           (act  (nth 0 ace))
           (prin (nth 1 ace))
           (apm  (nth 2 ace))
           (next (if (ace-perm-matches-p apm perm)
                     (if (eq act :allow)
                         (principal-add-unique prin allowed)
                       (if (eq prin :everyone)
                           nil
                         (principal-remove-all prin allowed)))
                   allowed)))
      (apply-aces-for-allowed (cdr rev-aces) perm next))))

(local
 (defthm acl-principal-list-p-of-apply-aces-for-allowed
   (implies (and (acl-ace-list-p rev-aces)
                 (acl-principal-list-p allowed))
            (acl-principal-list-p (apply-aces-for-allowed rev-aces perm allowed)))))

(defun reverse-ace-list-acc (xs acc)
  (declare (xargs :guard (and (acl-ace-list-p xs) (acl-ace-list-p acc))
                  :measure (len xs)
                  :verify-guards t))
  (if (atom xs)
      acc
    (reverse-ace-list-acc (cdr xs) (cons (car xs) acc))))

(local
 (defthm acl-ace-list-p-of-reverse-ace-list-acc
   (implies (and (acl-ace-list-p xs) (acl-ace-list-p acc))
            (acl-ace-list-p (reverse-ace-list-acc xs acc)))))

(defun reverse-lineage-acc (xs acc)
  (declare (xargs :guard (and (acl-lineage-p xs) (acl-lineage-p acc))
                  :measure (len xs)
                  :verify-guards t))
  (if (atom xs)
      acc
    (reverse-lineage-acc (cdr xs) (cons (car xs) acc))))

(local
 (defthm acl-lineage-p-of-reverse-lineage-acc
   (implies (and (acl-lineage-p xs) (acl-lineage-p acc))
            (acl-lineage-p (reverse-lineage-acc xs acc)))))

(defun apply-lineage-for-allowed (root-to-child perm allowed)
  (declare (xargs :guard (and (acl-lineage-p root-to-child)
                              (stringp perm)
                              (acl-principal-list-p allowed))
                  :measure (len root-to-child)
                  :verify-guards t))
  (if (atom root-to-child)
      allowed
    (apply-lineage-for-allowed
     (cdr root-to-child)
     perm
     (apply-aces-for-allowed (reverse-ace-list-acc (car root-to-child) nil) perm allowed))))

(defun principals-allowed-by-permission-lineage (lineage perm)
  "Compute principals allowed PERM across child-to-root ACL LINEAGE."
  (declare (xargs :guard (and (acl-lineage-p lineage) (stringp perm))
                  :verify-guards t))
  (apply-lineage-for-allowed (reverse-lineage-acc lineage nil) perm nil))

;;; Pure 5-Branch `IdentitySecurityPolicy.policy-permits?` Decision Reducer ---

(defun db-authz-status-p (x)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal x '(:ok :conflict :unauthorized :forbidden :other-error)) t nil))

(defun policy-permits-decision (perm anonymous-sentinel has-cred auth-ok db-status acl-lineage base-principals)
  "Pure decision kernel matching `cl/mer/security.lisp` `IdentitySecurityPolicy.policy-permits?`."
  (declare (xargs :guard (and (stringp perm)
                              (stringp anonymous-sentinel)
                              (booleanp has-cred)
                              (booleanp auth-ok)
                              (db-authz-status-p db-status)
                              (acl-lineage-p acl-lineage)
                              (acl-principal-list-p base-principals))
                  :verify-guards t))
  (cond
    ((equal perm anonymous-sentinel) :allowed)
    ((equal perm "")                 :denied)
    ((or (not has-cred) (not auth-ok))
     (acl-permits-lineage acl-lineage (list :everyone) perm))
    ((eq db-status :ok)
     (let ((dec (eval-acl-lineage-opt acl-lineage
                                      (cons (cons :perm perm) base-principals)
                                      perm)))
       (if dec dec :allowed)))
    ((eq db-status :conflict)     :http-409-conflict)
    ((eq db-status :unauthorized) :denied)
    ((eq db-status :forbidden)
     (acl-permits-lineage acl-lineage base-principals perm))
    (t :error)))
