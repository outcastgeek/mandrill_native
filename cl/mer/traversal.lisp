;;;; cl/mer/traversal.lisp
;;;;
;;;; Pyramid Resource-Tree Traversal & Location API (`ResourceNode`, `Traversable`,
;;;; `ITraverser`, `BoxedResource`, `TraversalOutcome`, `lineage`, `find-root`,
;;;; `find-resource`, `resource-path-segments`, `inside?`, `virtual-root`,
;;;; `traverse-resource-tree`, and `traverse-typed-root` for Negative Proof #23).

(cl:in-package #:mer)

;;; ---------------------------------------------------------------------------
;;; Strict RFC 3986 Path-Segment Splitting & Percent-Decoding (Backed by Rust)
;;; ---------------------------------------------------------------------------

(cl:defun %mer-parse-traversal-segments (path)
  "Split and strictly RFC 3986 percent-decode traversal PATH in Rust `libmandrill_runtime`."
  (cl:multiple-value-bind (st segments) (effect-server-internal:server-parse-traversal-segments path)
    (cl:if (cl:= st effect-internal:+mandrill-status-ok+)
           (cl:cons cl:t segments)
           (cl:cons cl:nil "malformed percent-encoding or forbidden NUL byte in traversal path"))))

(cl:defun %mer-starts-with-slash-p (s)
  (cl:and (cl:plusp (cl:length s)) (cl:char= (cl:char s 0) #\/)))

(cl:defun %mer-strip-explicit-view-prefix (seg)
  (cl:if (cl:and (cl:>= (cl:length seg) 2)
                 (cl:char= (cl:char seg 0) #\@)
                 (cl:char= (cl:char seg 1) #\@))
         (cl:cons cl:t (cl:subseq seg 2))
         (cl:cons cl:nil "")))

(eff:def-record BoxedResource (:prefix "boxed-resource" :make %make-boxed-resource)
  (name    String)
  (parent  (Optional BoxedResource))
  (payload eff:RawVal)
  (acl     eff:RawVal)
  (lookup  (String -> (Optional BoxedResource))))

(effect-internal:defmacro! boxed-resource (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `BoxedResource`:
     (mer:boxed-resource :name \"docs\" :parent parent-res :acl aces :lookup (fn (_) None))"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:boxed-resource requires an even keyword plist, got ~S" opts))
  (cl:let ((name-expr "")
           (parent-expr 'coalton-prelude:None)
           (payload-expr '(coalton:lisp (coalton:-> eff:RawVal) () cl:nil))
           (acl-expr '(coalton:lisp (coalton:-> eff:RawVal) () cl:nil))
           (lookup-expr '(coalton:fn (coalton:_) coalton-prelude:None)))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:name (cl:setf name-expr (cl:if (cl:keywordp v) (cl:string-downcase (cl:symbol-name v)) v)))
        (:parent
         (cl:setf parent-expr
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton-prelude:None)) 'coalton-prelude:None)
                    ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                    (cl:t `(coalton-prelude:Some ,v)))))
        (:payload
         (cl:setf payload-expr `(coalton:let ((,g!pay ,v)) (coalton:lisp (coalton:-> eff:RawVal) (,g!pay) ,g!pay))))
        (:acl
         (cl:let ((acl-form (cl:if (cl:and (cl:consp v) (cl:consp (cl:first v)) (cl:keywordp (cl:caar v)))
                                   `(acl-list ,@v)
                                   v)))
           (cl:setf acl-expr `(coalton:let ((,g!acl ,acl-form)) (coalton:lisp (coalton:-> eff:RawVal) (,g!acl) ,g!acl)))))
        (:lookup (cl:setf lookup-expr v))
        (cl:otherwise (cl:error "Unknown mer:boxed-resource option ~S" k))))
    `(%make-boxed-resource ,name-expr ,parent-expr ,payload-expr ,acl-expr ,lookup-expr)))

(eff:def-record (TraversalOutcome :node) (:prefix "traversal")
  (context   :node)
  (traversed (List String))
  (subpath   (List String))
  (view-name String)
  (root      :node))

(coalton-toplevel

  ;; Pyramid Traversal Typeclasses ---------------------------------------------

  (define-class (ResourceNode :node)
    (resource-parent (:node -> (Optional :node)))
    (resource-name (:node -> String)))

  (define-class (ResourceNode :node => Traversable :node)
    "Effectful Pyramid resource-tree traversal (enforced statically for Negative Proof #23)."
    (child-resource (:node * String -> (eff:Effect :r MerError (Optional :node)))))

  (define-instance (Eq BoxedResource)
    (define (== a b)
      (or (lisp (-> Boolean) (a b) (cl:eq a b))
          (and (== (.name a) (.name b))
               (== (.parent a) (.parent b))))))

  (define-instance (ResourceNode BoxedResource)
    (define (resource-parent r) (.parent r))
    (define (resource-name r) (.name r)))

  (define-instance (Traversable BoxedResource)
    (define (child-resource r seg) (eff:eff-succeed ((.lookup r) seg))))

  (define-class (ITraverser :t)
    (traverse-from-root
     (:t * BoxedResource * String -> (eff:Effect :r MerError (TraversalOutcome BoxedResource)))))

  ;; Location Helpers ----------------------------------------------------------

  (define (%lineage-acc cur acc)
    (match (resource-parent cur)
      ((None)        (reverse (Cons cur acc)))
      ((Some parent) (%lineage-acc parent (Cons cur acc)))))

  (declare lineage (ResourceNode :node => :node -> (List :node)))
  (define (lineage node) (%lineage-acc node Nil))

  (declare find-root (ResourceNode :node => :node -> :node))
  (define (find-root node)
    (match (resource-parent node)
      ((None)        node)
      ((Some parent) (find-root parent))))

  (define (%collect-path-segments nodes acc)
    (match nodes
      ((Nil) acc)
      ((Cons node rest)
       (let ((nm (resource-name node)))
         (match (resource-parent node)
           ((None)
            (if (eff:str-empty? nm)
                (%collect-path-segments rest acc)
                (%collect-path-segments rest (Cons nm acc))))
           ((Some _)
            (%collect-path-segments rest (Cons nm acc))))))))

  (declare resource-path-segments (ResourceNode :node => :node -> (List String)))
  (define (resource-path-segments node) (%collect-path-segments (lineage node) Nil))

  (define (%list-contains-node? target nodes)
    (match nodes
      ((Nil) False)
      ((Cons head rest) (or (== head target) (%list-contains-node? target rest)))))

  (declare inside? ((ResourceNode :node) (Eq :node) => :node * :node -> Boolean))
  (define (inside? candidate ancestor)
    (%list-contains-node? ancestor (lineage candidate)))

  ;; Path Resolution & Tree Traversal ------------------------------------------

  (declare %decode-path-segments (String -> (Result MerError (List String))))
  (define (%decode-path-segments path)
    (let ((parsed (lisp (-> eff:RawVal) (path) (%mer-parse-traversal-segments path))))
      (if (lisp (-> Boolean) (parsed) (cl:car parsed))
          (Ok (lisp (-> (List String)) (parsed) (cl:cdr parsed)))
          (Err (HttpBadRequest (lisp (-> String) (parsed) (cl:cdr parsed)))))))

  (define (%find-resource-steps cur segs)
    (match segs
      ((Nil) (eff:eff-succeed (Some cur)))
      ((Cons seg rest)
       (cond
         ((== seg ".") (%find-resource-steps cur rest))
         ((== seg "..")
          (match (resource-parent cur)
            ((None)        (eff:eff-succeed None))
            ((Some parent) (%find-resource-steps parent rest))))
         (True
          (do
            (opt-child <- (child-resource cur seg))
            (match opt-child
              ((None)       (eff:eff-succeed None))
              ((Some child) (%find-resource-steps child rest)))))))))

  (declare find-resource (Traversable :node => :node * String -> (eff:Effect :r MerError (Optional :node))))
  (define (find-resource resource path)
    (do
      (segs <- (eff:eff-from-result (%decode-path-segments path)))
      (let start = (if (lisp (-> Boolean) (path) (%mer-starts-with-slash-p path))
                       (find-root resource)
                       resource))
      (%find-resource-steps start segs)))

  (declare virtual-root (Traversable :node => (MerRequest :ctx) * :node -> (eff:Effect :r MerError :node)))
  (define (virtual-root req root)
    "Honor `X-Vhm-Root` request header when present, resolving the virtual root inside `root`'s tree."
    (let ((actual-root (find-root root)))
      (match (req-header req "x-vhm-root")
        ((None) (eff:eff-succeed actual-root))
        ((Some raw-vhm)
         (let ((trimmed (lisp (-> String) (raw-vhm) (%mer-trim-http-ws raw-vhm))))
           (if (or (eff:str-empty? trimmed) (== trimmed "/"))
               (eff:eff-succeed actual-root)
               (do
                 (opt-node <- (find-resource actual-root trimmed))
                 (eff:eff-from-optional
                  (fn () (HttpNotFound (eff:cat "Virtual root not found for X-Vhm-Root: " trimmed)))
                  opt-node))))))))

  (declare %traverse-steps
           (Traversable :node => :node * :node * (List String) * (List String)
            -> (eff:Effect :r MerError (TraversalOutcome :node))))
  (define (%traverse-steps root cur traversed-rev remaining)
    (match remaining
      ((Nil) (eff:eff-succeed (TraversalOutcome cur (reverse traversed-rev) Nil "" root)))
      ((Cons seg rest)
       (let ((explicit (lisp (-> eff:RawVal) (seg) (%mer-strip-explicit-view-prefix seg))))
         (if (lisp (-> Boolean) (explicit) (cl:car explicit))
             (eff:eff-succeed
              (TraversalOutcome cur (reverse traversed-rev) rest
                                (lisp (-> String) (explicit) (cl:cdr explicit)) root))
             (do
               (opt-child <- (child-resource cur seg))
               (match opt-child
                 ((Some child) (%traverse-steps root child (Cons seg traversed-rev) rest))
                 ((None) (eff:eff-succeed (TraversalOutcome cur (reverse traversed-rev) rest seg root))))))))))

  (declare traverse-resource-tree (Traversable :node => :node * String -> (eff:Effect :r MerError (TraversalOutcome :node))))
  (define (traverse-resource-tree root path)
    (do
      (segs <- (eff:eff-from-result (%decode-path-segments path)))
      (%traverse-steps root root Nil segs)))

  (declare traverse-typed-root
           (Traversable :root => :root * String -> (eff:Effect :r MerError (TraversalOutcome :root))))
  (define (traverse-typed-root root path)
    "Statically bounded entry point for `*traverse` routes (Negative Proof #23)."
    (traverse-resource-tree root path))

  (define-instance (ITraverser Unit)
    (define (traverse-from-root _ root path) (traverse-resource-tree root path))))
