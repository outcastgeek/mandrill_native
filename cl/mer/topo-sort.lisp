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

  ;; Deterministic Kahn Topological Sort (ACL2 Guard-Verified Kernel; Negative Proofs #11 & #12)

  (defun topo-sort-named-items (items &key (kind :generic))
    "Topologically sort ITEMS (`(:name s :over (...) :under (...))`) via the ACL2
guard-verified pure functional `mandrill-formal-kernels:topo-sort-kernel`.
`A :over B` adds edge `A -> B`; `A :under B` adds edge `B -> A`. Signals
`mandrill-mer-config-error` immediately on duplicates, unknown targets, or cycles."
    (let* ((by-name (mapcar (lambda (item) (cons (getf item :name) item)) items))
           (kernel-items (mapcar (lambda (item)
                                   (list (getf item :name)
                                         (getf item :over)
                                         (getf item :under)))
                                 items))
           (res (mandrill-formal-kernels:topo-sort-kernel kernel-items)))
      (if (eq (car res) :ok)
          (mapcar (lambda (name) (cdr (assoc name by-name :test #'string=)))
                  (cadr res))
          (let ((reason (cadr res))
                (detail (caddr res)))
            (case reason
              (:duplicate
               (%config-error "Duplicate ~A entry ~S" kind detail))
              (:unknown-ref
               (%config-error "Unknown ~A reference ~S" kind detail))
              (:self-loop
               (case kind
                 (:tween    (%config-error "Cycle detected in tween graph: self-dependency on ~S" detail))
                 (:deriver  (%config-error "Cycle detected in view derivers: self-dependency on ~S" detail))
                 (otherwise (%config-error "Cycle detected in ~A graph: self-dependency on ~S" kind detail))))
              (:cycle
               (case kind
                 (:tween    (%config-error "Cycle detected in tween graph involving: ~{~A~^, ~}" detail))
                 (:deriver  (%config-error "Cycle detected in view derivers involving: ~{~A~^, ~}" detail))
                 (otherwise (%config-error "Cycle detected in ~A graph involving: ~{~A~^, ~}" kind detail))))
              (otherwise
               (%config-error "Topological sort error (~S) in ~A graph: ~S" reason kind detail)))))))
