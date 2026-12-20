;;;; cl/mer/resource-tree-macro.lisp
;;;;
;;;; Declarative Pyramid resource-tree traversal macro (`mer:def-resource-tree`)
;;;; generating `ResourceNode`, `Traversable`, `HasAcl`, and router traversers.

(in-package #:mer-internal)

(effect-internal:defmacro! mer:def-resource-tree (name-or-opts &body clauses)
  "Declare a typed Pyramid traversal resource tree with automatic parent lineage,
`ResourceNode`, `Traversable`, `HasAcl`, and router traverser generation — zero manual
parent back-pointer plumbing or `BoxedResource` boilerplate."
  (let* ((tree-name (if (consp name-or-opts) (first name-or-opts) name-or-opts))
         (opts (if (consp name-or-opts) (rest name-or-opts) nil))
         (pkg (symbol-package tree-name))
         (self-sym (intern "SELF" pkg))
         (traverser-name (or (getf opts :traverser)
                             (intern (format nil "~A-TRAVERSER" (symbol-name tree-name)) pkg)))
         (specs (mapcar (lambda (c) (%parse-resource-clause c pkg)) clauses))
         (roots (remove-if-not (lambda (s) (eq (getf s :kind) :root)) specs)))
    (unless (= (length roots) 1)
      (error 'mer:mandrill-mer-config-error
             :diagnostic (format nil "def-resource-tree ~S requires exactly one :root, found ~D"
                                 tree-name (length roots))))
    (let ((by-struct (make-hash-table :test #'eq))
          (children-of (make-hash-table :test #'eq))
          (root-spec (first roots)))
      (dolist (s specs) (setf (gethash (getf s :struct) by-struct) s))
      (dolist (s specs)
        (let ((p (getf s :parent)))
          (when p
            (unless (gethash p by-struct)
              (error 'mer:mandrill-mer-config-error
                     :diagnostic (format nil "def-resource-tree ~S node ~S references unknown :parent ~S"
                                         tree-name (getf s :struct) p)))
            (push s (gethash p children-of)))))
      (let* ((struct-defs
               (loop for s in specs
                     for norm-fields = (mapcar (lambda (f)
                                                 (list (effect-internal:normalize-field-name (first f) pkg)
                                                       (effect-internal:resolve-type-spec (second f))))
                                               (getf s :fields))
                     append `((coalton:derive coalton-prelude:Eq)
                              (coalton:define-struct ,(getf s :struct) ,@norm-fields))))
             (type-ctors
               (loop for s in specs
                     collect (if (eq (getf s :kind) :root)
                                 `(,(getf s :ctor) ,(getf s :struct))
                                 `(,(getf s :ctor) ,(getf s :struct) ,tree-name))))
             (parent-cases
               (loop for s in specs
                     collect (if (eq (getf s :kind) :root)
                                 `((,(getf s :ctor) coalton:_) coalton-prelude:None)
                                 `((,(getf s :ctor) coalton:_ ,g!parent-res)
                                   (coalton-prelude:Some ,g!parent-res)))))
             (name-cases
               (loop for s in specs
                     for nexpr = (getf s :name-expr)
                     for sbind = (if (%tree-uses-sym-p nexpr self-sym) self-sym 'coalton:_)
                     collect (if (eq (getf s :kind) :root)
                                 `((,(getf s :ctor) ,sbind) ,nexpr)
                                 `((,(getf s :ctor) ,sbind coalton:_) ,nexpr))))
             (acl-cases
               (loop for s in specs
                     for aexpr = (%compile-acl-expr (getf s :acl-expr))
                     for sbind = (if (%tree-uses-sym-p aexpr self-sym) self-sym 'coalton:_)
                     collect (if (eq (getf s :kind) :root)
                                 `((,(getf s :ctor) ,sbind) ,aexpr)
                                 `((,(getf s :ctor) ,sbind coalton:_) ,aexpr))))
             (child-cases
               (loop for s in specs
                     for st = (getf s :struct)
                     for kids = (nreverse (copy-list (gethash st children-of)))
                     for cparams = (getf s :child-params)
                     for cbody = (getf s :child-body)
                     for casync = (getf s :child-async)
                     collect
                     (cond
                       ((or (eq (getf s :kind) :leaf) (null cbody))
                        `((,(getf s :ctor) coalton:_ ,@(unless (eq (getf s :kind) :root) '(coalton:_)))
                          (effect:eff-succeed coalton-prelude:None)))
                       (t
                        (let* ((seg-p (first cparams))
                               (self-p (second cparams))
                               (parent-p (third cparams))
                               (single-kid (and (= (length kids) 1) (first kids)))
                               (wrapped-body
                                 (if single-kid
                                     (let ((kctor (getf single-kid :ctor)))
                                       (if casync
                                           `(effect:eff-map
                                             (coalton-prelude:map (coalton:fn (,g!child-val) (,kctor ,g!child-val ,g!node)))
                                             ,cbody)
                                           `(effect:eff-succeed
                                             (coalton-prelude:map (coalton:fn (,g!child-val) (,kctor ,g!child-val ,g!node))
                                                                  ,cbody))))
                                     (if casync cbody `(effect:eff-succeed ,cbody))))
                               (with-seg
                                 (if (and seg-p (%tree-uses-sym-p cbody seg-p))
                                     `(coalton:let ((,seg-p ,g!seg)) ,wrapped-body)
                                     wrapped-body))
                               (self-bind (if (and self-p (%tree-uses-sym-p cbody self-p)) self-p 'coalton:_)))
                          (if (eq (getf s :kind) :root)
                              `((,(getf s :ctor) ,self-bind) ,with-seg)
                              (if (and parent-p (%tree-uses-sym-p cbody parent-p))
                                  (let* ((pspec (gethash (getf s :parent) by-struct))
                                         (pctor (getf pspec :ctor))
                                         (p-is-root (eq (getf pspec :kind) :root)))
                                    `((,(getf s :ctor) ,self-bind ,g!parent-res)
                                      (coalton:match ,g!parent-res
                                        ((,pctor ,parent-p ,@(unless p-is-root '(coalton:_))) ,with-seg)
                                        (coalton:_ (effect:eff-succeed coalton-prelude:None)))))
                                  `((,(getf s :ctor) ,self-bind coalton:_) ,with-seg))))))))
             (root-struct (getf root-spec :struct))
             (root-ctor (getf root-spec :ctor))
             (export-opt (getf opts :export :auto))
             (ctor-syms  (mapcar (lambda (s) (getf s :ctor)) specs))
             (exported (list* tree-name traverser-name
                              (append (mapcar (lambda (s) (getf s :struct)) specs)
                                      ctor-syms))))
        (register-resource-tree-traverser tree-name traverser-name)
        (dolist (c ctor-syms) (register-resource-tree-ctor c tree-name))
        (effect-internal:maybe-wrap-export
         export-opt exported
         `(progn
            (eval-when (:compile-toplevel :load-toplevel :execute)
              (register-resource-tree-traverser ',tree-name ',traverser-name)
              ,@(mapcar (lambda (c) `(register-resource-tree-ctor ',c ',tree-name)) ctor-syms))
            (coalton:coalton-toplevel
              ,@struct-defs
              (coalton:derive coalton-prelude:Eq)
              (coalton:define-type ,tree-name ,@type-ctors)
              (coalton:define-instance (mer:ResourceNode ,tree-name)
                (coalton:define (mer:resource-parent ,g!node)
                  (coalton:match ,g!node ,@parent-cases))
                (coalton:define (mer:resource-name ,g!node)
                  (coalton:match ,g!node ,@name-cases)))
              (coalton:define-instance (mer:Traversable ,tree-name)
                (coalton:define (mer:child-resource ,g!node ,g!seg)
                  (coalton:match ,g!node ,@child-cases)))
              (coalton:define-instance (mer:HasAcl ,tree-name)
                (coalton:define (mer:resource-acl ,g!node)
                  (coalton:match ,g!node ,@acl-cases)))
              (coalton:declare ,traverser-name
                               (((mer:MerRequest ,tree-name) coalton:-> (effect:Effect :r mer:MerError ,root-struct))
                                coalton:-> ((mer:MerRequest ,tree-name) coalton:-> (effect:Effect :r mer:MerError (mer:MerRequest ,tree-name)))))
              (coalton:define (,traverser-name ,g!build-root)
                (coalton:fn (,g!req)
                  (coalton:match (mer:request-match-param ,g!req "traverse")
                    ((coalton-prelude:None)
                     (coalton:let ((,g!parent-res (coalton-prelude:map mer:resource-acl
                                                                       (mer:lineage (mer:request-context ,g!req)))))
                       (coalton:progn
                         (mer:request-reified-set ,g!req "mer:ctx:acl-lineage"
                                                  (coalton:lisp (coalton:-> effect:RawVal) (,g!parent-res)
                                                    ,g!parent-res))
                         (effect:eff-succeed ,g!req))))
                    ((coalton-prelude:Some ,g!rest)
                     (coalton:do
                       (,g!root coalton:<- (,g!build-root ,g!req))
                       (,g!outcome coalton:<- (mer:traverse-typed-root (,root-ctor ,g!root)
                                                                       (effect:cat "/" ,g!rest)))
                       (coalton:let ((,g!parent-res
                                       (coalton-prelude:map mer:resource-acl (mer:lineage (mer:traversal-context ,g!outcome))))
                                     (,g!child-val
                                       (mer:request-with-traversal
                                        ,g!req
                                        (mer:traversal-context ,g!outcome)
                                        (mer:traversal-traversed ,g!outcome)
                                        (mer:traversal-subpath ,g!outcome)
                                        (mer:traversal-view-name ,g!outcome))))
                         (effect:eff-sync
                          (coalton:fn ()
                            (coalton:progn
                              (mer:request-reified-set ,g!child-val "mer:ctx:acl-lineage"
                                                       (coalton:lisp (coalton:-> effect:RawVal) (,g!parent-res)
                                                         ,g!parent-res))
                              ,g!child-val))))))))))))))))

