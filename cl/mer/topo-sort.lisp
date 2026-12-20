;;;; cl/mer/topo-sort.lisp
;;;;
;;;; Deterministic Kahn topological sort for Pyramid Layer-2 tweens (`INGRESS` ->
;;;; custom -> `EXCVIEW` -> `MAIN`) and all 8+ Pyramid view derivers
;;;; (Negative Proofs #11 & #12).

(cl:in-package #:mer-internal)

;; Pyramid Anchor Constants & Canonical 8 Built-In Deriver Order -------------

(eval-when (:compile-toplevel :load-toplevel :execute)
  (unless (boundp 'mer:ingress) (defconstant mer:ingress 'mer:ingress))
  (unless (boundp 'mer:excview) (defconstant mer:excview 'mer:excview))
  (unless (boundp 'mer:main)    (defconstant mer:main    'mer:main))
  (defparameter *built-in-deriver-chain*
    '("predicated" "secured" "csrf" "wrapper" "http-cache" "rendered" "decorated" "user-view")))

  (defun %canonical-tween-name (designator)
    (let ((val (%unwrap-quote designator)))
      (flet ((anchor-or (up fallback)
               (cond
                 ((string= up "INGRESS") "INGRESS")
                 ((string= up "EXCVIEW") "EXCVIEW")
                 ((string= up "MAIN")    "MAIN")
                 (t fallback))))
        (cond
          ((stringp val)
           (when (zerop (length val)) (%config-error "Tween name must not be empty"))
           (anchor-or (string-upcase val) (string-downcase val)))
          ((keywordp val)
           (let ((s (symbol-name val)))
             (anchor-or (string-upcase s) (substitute #\: #\/ (string-downcase s)))))
          ((and (symbolp val) (not (null val)))
           (let ((up (string-upcase (symbol-name val)))
                 (pkg (symbol-package val)))
             (anchor-or up
                        (if pkg
                            (format nil "~A:~A"
                                    (string-downcase (package-name pkg))
                                    (string-downcase (symbol-name val)))
                            (string-downcase (symbol-name val))))))
          (t (%config-error "Tween name must be a symbol, keyword, or string, got ~S" designator))))))

  (defun %canonical-deriver-name (designator)
    (let* ((val (%unwrap-quote designator))
           (raw (cond
                  ((stringp val) (substitute #\- #\_ (string-downcase val)))
                  ((and (symbolp val) (not (null val)))
                   (substitute #\- #\_ (string-downcase (symbol-name val))))
                  (t (%config-error "View deriver name must be a symbol, keyword, or string, got ~S"
                                    designator)))))
      (when (zerop (length raw)) (%config-error "View deriver name must not be empty"))
      (if (member raw *built-in-deriver-chain* :test #'string=)
          raw
          (if (and (symbolp val) (not (keywordp val)) (symbol-package val))
              (format nil "~A:~A" (string-downcase (package-name (symbol-package val))) raw)
              raw))))

  (defun %as-name-list (val normalizer)
    (cond
      ((null val) nil)
      ((and (consp val) (eq (first val) 'quote))
       (let ((inner (second val)))
         (if (listp inner) (mapcar normalizer inner) (list (funcall normalizer inner)))))
      ((listp val) (mapcar normalizer val))
      (t (list (funcall normalizer val)))))

  ;; Deterministic Kahn Topological Sort (Negative Proofs #11 & #12) -----------

  (defun topo-sort-named-items (items &key (kind :generic))
    "Topologically sort ITEMS (`(:name s :over (...) :under (...))`) via Kahn's algorithm.
`A :over B` adds edge `A -> B`; `A :under B` adds edge `B -> A`. Signals
`mandrill-mer-config-error` immediately on cycles or unknown dependency targets."
    (let ((by-name (make-hash-table :test 'equal))
          (order-index (make-hash-table :test 'equal))
          (adj (make-hash-table :test 'equal))
          (in-degree (make-hash-table :test 'equal))
          (names nil))
      (loop for item in items
            for idx from 0
            for name = (getf item :name)
            do (when (gethash name by-name)
                 (%config-error "Duplicate ~A entry ~S" kind name))
               (setf (gethash name by-name) item
                     (gethash name order-index) idx
                     (gethash name adj) nil
                     (gethash name in-degree) 0)
               (push name names))
      (setf names (nreverse names))
      (labels ((add-edge (from to)
                 (unless (gethash from by-name) (%config-error "Unknown ~A reference ~S" kind from))
                 (unless (gethash to by-name)   (%config-error "Unknown ~A reference ~S" kind to))
                 (when (string= from to)
                   (case kind
                     (:tween   (%config-error "Cycle detected in tween graph: self-dependency on ~S" from))
                     (:deriver (%config-error "Cycle detected in view derivers: self-dependency on ~S" from))
                     (otherwise (%config-error "Cycle detected in ~A graph: self-dependency on ~S" kind from))))
                 (unless (member to (gethash from adj) :test #'string=)
                   (push to (gethash from adj))
                   (incf (gethash to in-degree)))))
        (dolist (item items)
          (let ((name (getf item :name)))
            (dolist (target (getf item :over))  (add-edge name target))
            (dolist (target (getf item :under)) (add-edge target name)))))
      (let ((ready (loop for n in names when (zerop (gethash n in-degree)) collect n))
            (sorted nil))
        (labels ((insert-ready (node)
                   (setf ready (merge 'list ready (list node)
                                      (lambda (a b) (< (gethash a order-index) (gethash b order-index)))))))
          (loop while ready do
            (let ((cur (pop ready)))
              (push (gethash cur by-name) sorted)
              (dolist (nbr (gethash cur adj))
                (when (zerop (decf (gethash nbr in-degree)))
                  (insert-ready nbr))))))
        (setf sorted (nreverse sorted))
        (when (< (length sorted) (length items))
          (let ((cycle-nodes (loop for n in names when (plusp (gethash n in-degree)) collect n)))
            (case kind
              (:tween    (%config-error "Cycle detected in tween graph involving: ~{~A~^, ~}" cycle-nodes))
              (:deriver  (%config-error "Cycle detected in view derivers involving: ~{~A~^, ~}" cycle-nodes))
              (otherwise (%config-error "Cycle detected in ~A graph involving: ~{~A~^, ~}" kind cycle-nodes)))))
        sorted)))
