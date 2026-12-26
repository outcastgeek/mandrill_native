;;;; cl/formal/kernels/topo-sort-kernel.lisp
;;;;
;;;; Domain 4: Guard-verified pure ANSI-CL deterministic Kahn topological sort
;;;; kernel for Pyramid Layer-2 tweens (`INGRESS -> EXCVIEW -> MAIN`) and all 8+
;;;; Pyramid view derivers.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; executed directly in SBCL by `cl/mer/topo-sort.lisp` with ZERO hash tables.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; Input Representation ------------------------------------------------------
;;; Each item is `(list name over-names under-names)` where `name` is a string
;;; and `over-names`/`under-names` are string lists.
;;; Edge `(cons from to)` means `from` MUST precede `to`:
;;;   - `A :over B`  adds `(cons A B)`
;;;   - `A :under B` adds `(cons B A)`

(defun topo-item-p (x)
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp x)
       (equal (len x) 3)
       (stringp (nth 0 x))
       (string-listp (nth 1 x))
       (string-listp (nth 2 x))))

(defun topo-item-list-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (topo-item-p (car xs))
         (topo-item-list-p (cdr xs)))))

(defun topo-edge-p (e)
  (declare (xargs :guard t :verify-guards t))
  (and (consp e) (stringp (car e)) (stringp (cdr e))))

(defun topo-edge-list-p (es)
  (declare (xargs :guard t :verify-guards t))
  (if (atom es)
      (null es)
    (and (topo-edge-p (car es))
         (topo-edge-list-p (cdr es)))))

(defun topo-item-names (items)
  (declare (xargs :guard (topo-item-list-p items)
                  :measure (len items)
                  :verify-guards t))
  (if (atom items)
      nil
    (cons (nth 0 (car items)) (topo-item-names (cdr items)))))

(local
 (defthm string-listp-of-topo-item-names
   (implies (topo-item-list-p items)
            (string-listp (topo-item-names items)))))

(defun find-duplicate-string (xs seen)
  (declare (xargs :guard (and (string-listp xs) (string-listp seen))
                  :measure (len xs)
                  :verify-guards t))
  (if (atom xs)
      nil
    (if (member-equal (car xs) seen)
        (car xs)
      (find-duplicate-string (cdr xs) (cons (car xs) seen)))))

;;; Edge Extraction & Validation ----------------------------------------------

(defun make-over-edges (from targets)
  (declare (xargs :guard (and (stringp from) (string-listp targets))
                  :measure (len targets)
                  :verify-guards t))
  (if (atom targets)
      nil
    (cons (cons from (car targets))
          (make-over-edges from (cdr targets)))))

(defun make-under-edges (to targets)
  (declare (xargs :guard (and (stringp to) (string-listp targets))
                  :measure (len targets)
                  :verify-guards t))
  (if (atom targets)
      nil
    (cons (cons (car targets) to)
          (make-under-edges to (cdr targets)))))

(local
 (defthm topo-edge-list-p-of-make-over-edges
   (implies (and (stringp from) (string-listp targets))
            (topo-edge-list-p (make-over-edges from targets)))))

(local
 (defthm topo-edge-list-p-of-make-under-edges
   (implies (and (stringp to) (string-listp targets))
            (topo-edge-list-p (make-under-edges to targets)))))

(local
 (defthm topo-edge-list-p-of-append
   (implies (and (topo-edge-list-p a) (topo-edge-list-p b))
            (topo-edge-list-p (append a b)))))

(defun collect-item-edges (items)
  (declare (xargs :guard (topo-item-list-p items)
                  :measure (len items)
                  :verify-guards t))
  (if (atom items)
      nil
    (let* ((it (car items))
           (nm (nth 0 it)))
      (append (make-over-edges nm (nth 1 it))
              (append (make-under-edges nm (nth 2 it))
                      (collect-item-edges (cdr items)))))))

(local
 (defthm topo-edge-list-p-of-collect-item-edges
   (implies (topo-item-list-p items)
            (topo-edge-list-p (collect-item-edges items)))))

(defun dedup-edges (es acc)
  (declare (xargs :guard (and (topo-edge-list-p es) (topo-edge-list-p acc))
                  :measure (len es)
                  :verify-guards t))
  (if (atom es)
      acc
    (if (member-equal (car es) acc)
        (dedup-edges (cdr es) acc)
      (dedup-edges (cdr es) (cons (car es) acc)))))

(local
 (defthm topo-edge-list-p-of-dedup-edges
   (implies (and (topo-edge-list-p es) (topo-edge-list-p acc))
            (topo-edge-list-p (dedup-edges es acc)))))

(defun find-unknown-edge-ref (edges names)
  (declare (xargs :guard (and (topo-edge-list-p edges) (string-listp names))
                  :measure (len edges)
                  :verify-guards t))
  (if (atom edges)
      nil
    (let ((e (car edges)))
      (cond ((not (member-equal (car e) names)) (car e))
            ((not (member-equal (cdr e) names)) (cdr e))
            (t (find-unknown-edge-ref (cdr edges) names))))))

(defun find-self-loop-edge (edges)
  (declare (xargs :guard (topo-edge-list-p edges)
                  :measure (len edges)
                  :verify-guards t))
  (if (atom edges)
      nil
    (if (equal (caar edges) (cdar edges))
        (caar edges)
      (find-self-loop-edge (cdr edges)))))

;;; Deterministic Pure Kahn Loop (Input-Order Tie-Breaking) -------------------

(defun has-incoming-from-remaining-p (node remaining edges)
  (declare (xargs :guard (and (stringp node)
                              (string-listp remaining)
                              (topo-edge-list-p edges))
                  :measure (len edges)
                  :verify-guards t))
  (if (atom edges)
      nil
    (let ((e (car edges)))
      (if (and (equal (cdr e) node)
               (member-equal (car e) remaining))
          t
        (has-incoming-from-remaining-p node remaining (cdr edges))))))

(defun find-first-ready-node (scan remaining edges)
  "Pick the earliest node in SCAN (preserving input order) with 0 incoming edges from REMAINING."
  (declare (xargs :guard (and (string-listp scan)
                              (string-listp remaining)
                              (topo-edge-list-p edges))
                  :measure (len scan)
                  :verify-guards t))
  (if (atom scan)
      nil
    (if (not (has-incoming-from-remaining-p (car scan) remaining edges))
        (car scan)
      (find-first-ready-node (cdr scan) remaining edges))))

(defun remove-string-once (target xs)
  (declare (xargs :guard (and (stringp target) (string-listp xs))
                  :measure (len xs)
                  :verify-guards t))
  (if (atom xs)
      nil
    (if (equal (car xs) target)
        (cdr xs)
      (cons (car xs) (remove-string-once target (cdr xs))))))

(local
 (defthm string-listp-of-remove-string-once
   (implies (string-listp xs)
            (string-listp (remove-string-once target xs)))))

(local
 (defthm stringp-of-find-first-ready-node
   (implies (and (string-listp scan)
                 (find-first-ready-node scan remaining edges))
            (stringp (find-first-ready-node scan remaining edges)))))

(local
 (defthm member-of-find-first-ready-node
   (implies (find-first-ready-node scan remaining edges)
            (member-equal (find-first-ready-node scan remaining edges) scan))))

(local
 (defthm len-remove-string-once-decreases
   (implies (member-equal target xs)
            (< (len (remove-string-once target xs)) (len xs)))))

(defun kahn-loop (remaining edges acc-rev)
  "Deterministic Kahn topological sort with explicit decreasing measure `(len remaining)`."
  (declare (xargs :guard (and (string-listp remaining)
                              (topo-edge-list-p edges)
                              (string-listp acc-rev))
                  :measure (len remaining)
                  :verify-guards t))
  (if (atom remaining)
      (list :ok (revappend acc-rev nil))
    (let ((pick (find-first-ready-node remaining remaining edges)))
      (if (null pick)
          (list :err :cycle remaining)
        (kahn-loop (remove-string-once pick remaining)
                   edges
                   (cons pick acc-rev))))))

(defun topo-sort-kernel (items)
  "Validate and topologically sort ITEMS (`((name over under) ...)`) via deterministic Kahn sort.
Returns `(:ok ordered-names)` or `(:err reason detail)`."
  (declare (xargs :guard (topo-item-list-p items)
                  :verify-guards t))
  (let* ((names (topo-item-names items))
         (dup   (find-duplicate-string names nil)))
    (if dup
        (list :err :duplicate dup)
      (let* ((raw-edges (collect-item-edges items))
             (edges     (dedup-edges raw-edges nil))
             (unk       (find-unknown-edge-ref edges names)))
        (if unk
            (list :err :unknown-ref unk)
          (let ((self (find-self-loop-edge edges)))
            (if self
                (list :err :self-loop self)
              (kahn-loop names edges nil))))))))
