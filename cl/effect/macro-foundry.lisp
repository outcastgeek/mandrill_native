;;;; cl/effect/macro-foundry.lisp
;;;;
;;;; Hygienic Common Lisp + Coalton 0.2 Macro Foundry grounded in
;;;; Sister Miriam Joseph's *The Trivium* and Doug Hoyte's *Let Over Lambda*
;;;; (see `CL_COALTON_TRIVIUM.md`).
;;;;
;;;; Provides:
;;;; - `defmacro/g!` & `defmacro!` (*Let Over Lambda* §3.5-3.6): automatic `g!`
;;;;   gensyms and `o!` once-only evaluation (forbidding `&optional` + `&key` mixing).
;;;; - `defunits` (*Let Over Lambda* §5.2): compile-time unit-chaining macros
;;;;   (`bytes`, `seconds`, `ms`) folding to exact constants with 0 runtime dispatch.
;;;; - Contracting Coalton domain & foundry macros (`def-fn`, `def-id`, `def-enum`,
;;;;   `def-domain-error`, `def-record`, `def-env`, `def-ffi-effect`) emitting
;;;;   invisible `(coalton:declare ...)` forms for 0 compiler warnings and >= 80%
;;;;   First-Imposition domain signal.

(in-package #:effect-internal)

(eval-when (:compile-toplevel :load-toplevel :execute)

  ;; Core symbol & tree utilities (*Let Over Lambda* Ch. 3 & Ch. 5) ------------

  (defun mkstr (&rest args)
    "Concatenate the printed representations of `args` into a string."
    (with-output-to-string (s)
      (dolist (a args) (princ a s))))

  (defun symb-in (package &rest args)
    "Intern uppercased concatenation of `args` in `package`."
    (values (intern (string-upcase (apply #'mkstr args)) package)))

  (defun symb (&rest args)
    "Intern uppercased concatenation of `args` in `*package*`."
    (apply #'symb-in *package* args))

  (defun flatten-tree (x)
    "Flatten nested cons tree `x` (including SBCL backquote `sb-int:comma` structs) into a list of atoms."
    (labels ((rec (node acc)
               (cond
                 ((null node) acc)
                 #+sbcl ((sb-int:comma-p node) (rec (sb-int:comma-expr node) acc))
                 ((atom node) (cons node acc))
                 (t (rec (car node) (rec (cdr node) acc))))))
      (rec x nil)))

  (defun camel->kebab (name-or-sym)
    "Convert `DrinkId` -> `\"DRINK-ID\"`, `OrderStatus` -> `\"ORDER-STATUS\"`."
    (let* ((raw (if (symbolp name-or-sym) (symbol-name name-or-sym) (string name-or-sym)))
           (len (length raw)))
      (with-output-to-string (out)
        (loop for i from 0 below len
              for ch = (char raw i)
              for prev = (when (> i 0) (char raw (1- i)))
              for next = (when (< (1+ i) len) (char raw (1+ i)))
              do (when (and prev
                            (upper-case-p ch)
                            (or (lower-case-p prev)
                                (digit-char-p prev)
                                (and (upper-case-p prev) next (lower-case-p next))))
                   (write-char #\- out))
                 (write-char (char-upcase ch) out)))))

  (defun kebab->snake (name-or-sym)
    "Convert `price-cents` -> `\"price_cents\"` for canonical JSON field keys."
    (let ((s (string-downcase (if (symbolp name-or-sym) (symbol-name name-or-sym) (string name-or-sym)))))
      (substitute #\_ #\- s)))

  (defun g!-symbol-p (s)
    "True when `s` is a non-keyword symbol prefixed with `G!`."
    (and (symbolp s)
         (not (keywordp s))
         (> (length (symbol-name s)) 2)
         (string-equal (symbol-name s) "G!" :end1 2)))

  (defun o!-symbol-p (s)
    "True when `s` is a non-keyword symbol prefixed with `O!`."
    (and (symbolp s)
         (not (keywordp s))
         (> (length (symbol-name s)) 2)
         (string-equal (symbol-name s) "O!" :end1 2)))

  (defun o!-symbol-to-g!-symbol (s)
    (let ((pkg (or (symbol-package s) *package*)))
      (symb-in pkg "G!" (subseq (symbol-name s) 2))))

  (defun %reject-mixed-optional-and-key (macro-name lambda-list)
    "Reject mixing `&optional` and `&key` in macro destructuring lists (*LOL* p. 64 fn. 20)."
    (let ((flat (flatten-tree lambda-list)))
      (when (and (member '&optional flat) (member '&key flat))
        (error "Macro ~S mixes &optional and &key in lambda list ~S (forbidden by CL_COALTON_TRIVIUM.md)"
               macro-name lambda-list))))

  ;; Compile-time unit-chaining resolver (`defunits`, *LOL* §5.2) --------------

  (defun %defunits-chaining (unit spec-pairs prev)
    (when (member unit prev :test #'string-equal)
      (error "Cyclic unit definition in defunits involving ~S (~S)" unit (reverse prev)))
    (let ((entry (find unit spec-pairs :key #'first :test #'string-equal)))
      (unless entry
        (error "Unknown unit ~S referenced in defunits" unit))
      (let ((spec (second entry)))
        (if (consp spec)
            (* (first spec)
               (%defunits-chaining (second spec) spec-pairs (cons unit prev)))
            spec))))

  ;; Optional cross-package symbol lookup for DAG-clean domain macros ----------

  (defun %maybe-pkg-sym (pkg-name sym-name)
    (let ((pkg (find-package pkg-name)))
      (when pkg
        (multiple-value-bind (sym status) (find-symbol sym-name pkg)
          (when status sym)))))

  (defun %require-pkg-sym (pkg-name sym-name feature-label)
    (or (%maybe-pkg-sym pkg-name sym-name)
        (error "~A requires system/package ~A to be loaded (missing symbol ~A:~A)"
               feature-label pkg-name pkg-name sym-name)))

  ;; Shared Coalton signature builders -----------------------------------------

  (defun %interleave-coalton-star (types &optional (pkg *package*))
    (cond
      ((null types) (list (intern "VOID" pkg)))
      ((null (cdr types)) (list (car types)))
      (t (cons (car types) (cons 'cl:* (%interleave-coalton-star (cdr types) pkg))))))

  (defun %build-coalton-fn-sig (constraints param-types return-type &optional (pkg *package*))
    (let ((fn-type (append (%interleave-coalton-star param-types pkg)
                           (list 'coalton:-> return-type))))
      (cond
        ((null constraints) fn-type)
        ((null (cdr constraints)) (append (car constraints) (list 'coalton:=>) fn-type))
        (t (append constraints (list 'coalton:=>) fn-type)))))

  (defun opt-true-p (val)
    "Return T unless VAL is a false macro option (`nil`, `coalton:Nil`, `coalton:False`, or `:false`).
     Explicitly accepts `t`, `coalton:True`, `:true`, and non-false option values."
    (not (or (null val)
             (eq val 'coalton:Nil)
             (eq val 'coalton:False)
             (eq val :false))))

  (defun %opt-true-p (val)
    "Backward-compatible alias for `opt-true-p`."
    (opt-true-p val))

  (defun %opt-explicit-true-p (val)
    "Return T only when VAL is an explicit boolean true literal (`t`, `coalton:True`, `:true`)."
    (or (eq val t)
        (eq val 'coalton:True)
        (eq val :true)))

  (defun %eval-int-const (form context)
    "Evaluate integer literal or bound integer constant symbol (e.g. `ffi:+mandrill-status-*+`)."
    (cond
      ((integerp form) form)
      ((and (symbolp form) (not (keywordp form)) (boundp form) (integerp (symbol-value form)))
       (symbol-value form))
      (t (error "~A expects an integer literal or bound integer constant symbol, got ~S" context form))))

  (defvar *sql-row-columns* (make-hash-table :test 'equal)
    "Compile-time registry mapping SQL row record type symbols to ordered snake_case SQL column name strings.")

  (defun %sql-row-registry-key (type-sym)
    (if (symbolp type-sym)
        (cons (and (symbol-package type-sym) (package-name (symbol-package type-sym)))
              (symbol-name type-sym))
        type-sym))

  (defun register-sql-row-columns (type-sym columns)
    "Register ordered SQL column name strings for record TYPE-SYM in `*sql-row-columns*`."
    (setf (gethash (%sql-row-registry-key type-sym) *sql-row-columns*) columns))

  (defun lookup-sql-row-columns (type-sym)
    "Return the registered ordered list of SQL column name strings for TYPE-SYM, or NIL."
    (gethash (%sql-row-registry-key type-sym) *sql-row-columns*))

  (defun %optional-type-p (ftype)
    "Return T when FTYPE is a Coalton `(Optional T)` type expression."
    (and (consp ftype)
         (= (length ftype) 2)
         (symbolp (first ftype))
         (string-equal (symbol-name (first ftype)) "OPTIONAL")))

  (defun expand-record-builder (builder-name ctor-fn field-descriptors args)
    "Expand a Clojure/Malli keyword-spec constructor macro validating required fields at macroexpansion time.
     Each entry in FIELD-DESCRIPTORS is `(:kw :field :required bool :has-default bool :default form)`."
    (unless (evenp (length args))
      (error "~S expects an even number of keyword/value arguments, got ~S" builder-name args))
    (let ((allowed (mapcar (lambda (d) (getf d :kw)) field-descriptors))
          (supplied (make-hash-table :test 'eq)))
      (loop for (k v) on args by #'cddr do
        (unless (member k allowed :test #'eq)
          (error "~S: unknown keyword ~S (allowed: ~{~S~^, ~})" builder-name k allowed))
        (multiple-value-bind (_ present) (gethash k supplied)
          (declare (ignore _))
          (when present
            (error "~S: duplicate keyword ~S" builder-name k)))
        (setf (gethash k supplied) v))
      (let ((ordered-vals
              (loop for desc in field-descriptors
                    for kw = (getf desc :kw)
                    collect (multiple-value-bind (val present) (gethash kw supplied)
                              (cond
                                (present val)
                                ((getf desc :has-default) (getf desc :default))
                                ((not (getf desc :required)) 'coalton-prelude:None)
                                (t (error "~S requires ~S (zero hidden defaults)" builder-name kw)))))))
        `(,ctor-fn ,@ordered-vals))))

  (defvar *auto-export-packages* (make-hash-table :test 'equal))

  (defun enable-auto-export (package-designator)
    "Mark PACKAGE-DESIGNATOR so defining macros automatically export their public symbols."
    (let ((pkg-name (if (packagep package-designator)
                        (package-name package-designator)
                        (string-upcase (string package-designator)))))
      (setf (gethash pkg-name *auto-export-packages*) t)))

  (defun auto-export-package-p (&optional (pkg *package*))
    (and pkg (not (null (gethash (package-name pkg) *auto-export-packages*)))))

  (defun %public-auto-export-sym-p (sym)
    (and (symbolp sym)
         (not (keywordp sym))
         (let ((name (symbol-name sym)))
           (and (plusp (length name))
                (not (char= (char name 0) #\%))))))

  (defun maybe-wrap-export (export-p syms body-form &key (pkg *package*))
    "Emit `(eval-when (...) (export ...))` when EXPORT-P is explicitly true or `:auto` in an
     auto-exporting package (skipping `%`-prefixed internal helpers in `:auto` mode)."
    (let* ((auto-p (eq export-p :auto))
           (effective (if auto-p (auto-export-package-p pkg) (opt-true-p export-p)))
           (filtered (remove-duplicates
                      (remove-if-not (if auto-p #'%public-auto-export-sym-p #'symbolp)
                                     (remove nil syms)))))
      (if (and effective filtered)
          `(cl:progn
             (cl:eval-when (:compile-toplevel :load-toplevel :execute)
               (cl:export ',filtered ,(package-name pkg)))
             ,body-form)
          body-form)))

  (defun %wrap-with-optional-export (export-p syms body-form)
    (maybe-wrap-export export-p syms body-form))

  (defun normalize-field-name (name pkg)
    "Accept either a symbol or a Malli-style keyword field name (`:slug` -> `slug` in `pkg`)."
    (cond
      ((keywordp name) (intern (symbol-name name) pkg))
      ((symbolp name)  name)
      (t (error "Expected symbol or keyword field name, got ~S" name))))

  (defun resolve-type-spec (spec)
    "Resolve canonical Malli-style keyword type & schema specifications into Coalton types
     while preserving explicit Coalton type expressions unchanged (ZERO synonym sprawl):
       :string / (:string ...) -> String, :i64 / (:i64 ...) -> I64,
       :i32 -> I32, :u64 -> U64, :u32 -> U32, :u16 -> U16, :ufix -> UFix, :f64 -> F64,
       :bool / (:bool ...) -> Boolean, (:enum ...) -> String,
       :octets -> effect:Octets, :raw -> effect:RawVal, :unit -> Unit,
       (:opt T) -> (Optional T), (:list T) -> (List T), (:tuple A B) -> (Tuple A B),
       (:refine pred msg inner) -> inner's type, (:map Ctor ...) -> Ctor."
    (cond
      ((keywordp spec)
       (case spec
         (:string  'coalton:String)
         (:uuid    'coalton:String)
         (:slug    'coalton:String)
         (:i64     'coalton:I64)
         (:i32     'coalton:I32)
         (:u64     'coalton:U64)
         (:u32     'coalton:U32)
         (:u16     'coalton:U16)
         (:ufix    'coalton:UFix)
         (:f64     'coalton:F64)
         (:bool    'coalton:Boolean)
         (:octets  'effect:Octets)
         (:raw     'effect:RawVal)
         (:unit    'coalton:Unit)
         (otherwise spec)))
      ((consp spec)
       (case (first spec)
         (:string  'coalton:String)
         (:uuid    'coalton:String)
         (:slug    'coalton:String)
         (:i64     'coalton:I64)
         (:u64     'coalton:U64)
         (:f64     'coalton:F64)
         (:bool    'coalton:Boolean)
         (:enum    'coalton:String)
         (:refine
          (unless (= (length spec) 4)
            (error "(:refine pred msg inner) expects 3 arguments, got ~S" spec))
          (resolve-type-spec (fourth spec)))
         (:map
          (unless (>= (length spec) 2)
            (error "(:map Ctor ...) expects a constructor type, got ~S" spec))
          (second spec))
         (:opt
          (unless (= (length spec) 2)
            (error "(:opt T) expects 1 type argument, got ~S" spec))
          `(coalton-prelude:Optional ,(resolve-type-spec (second spec))))
         (:list
          (unless (= (length spec) 2)
            (error "(:list T) expects 1 type argument, got ~S" spec))
          `(coalton:List ,(resolve-type-spec (second spec))))
         (:tuple
          (unless (= (length spec) 3)
            (error "(:tuple A B) expects 2 type arguments, got ~S" spec))
          `(coalton-prelude:Tuple ,(resolve-type-spec (second spec))
                                  ,(resolve-type-spec (third spec))))
         (otherwise
          (mapcar #'resolve-type-spec spec))))
      (t spec)))

  (defun %parse-record-field (spec pkg)
    "Parse `(field-name FieldType [:json \"key\" | :kw | nil] [:col \"col\" | :kw]
            [:accessor sym] [:with sym] [:with-some sym] [:arg :kw] [:default form] [:schema spec])`.
     Accepts Coalton symbols, Malli keyword types (`:string`), and Malli schema specs (`(:int :min 1)`)."
    (unless (and (consp spec) (symbolp (car spec)) (consp (cdr spec)))
      (error "def-record field must be `(name Type [:json ...] [:col ...] [:accessor ...] [:with ...] [:with-some ...] [:default ...] [:schema ...])`, got ~S" spec))
    (let ((fname (normalize-field-name (first spec) pkg))
          (raw-spec (second spec))
          (ftype (resolve-type-spec (second spec)))
          (rest  (cddr spec))
          (json-key :auto)
          (sql-col nil)
          (accessor nil)
          (with-fn nil)
          (with-some-fn nil)
          (arg-kw nil)
          (has-default nil)
          (default-val nil)
          (schema-opt nil))
      (unless (evenp (length rest))
        (error "def-record field ~S options must be a keyword plist, got ~S" fname rest))
      (loop while rest do
        (let ((k (pop rest)) (v (pop rest)))
          (case k
            (:json      (setf json-key v))
            (:col       (setf sql-col v))
            (:accessor  (setf accessor v))
            (:with      (setf with-fn v))
            (:with-some (setf with-some-fn v))
            (:arg       (setf arg-kw v))
            (:default   (setf has-default t default-val v))
            (:schema    (setf schema-opt v))
            (otherwise  (error "Unknown def-record field option ~S on field ~S" k fname)))))
      (list :name fname :type ftype :raw-spec raw-spec :json json-key :col sql-col
            :accessor accessor :with with-fn :with-some with-some-fn
            :arg arg-kw :has-default has-default :default default-val :schema schema-opt)))

  (defun %record-field-json-key (type-name field)
    "Resolve the JSON wire key string for a `def-record` field, or NIL if omitted from JSON."
    (let ((jopt (getf field :json))
          (fname (getf field :name)))
      (when (opt-true-p jopt)
        (cond
          ((or (eq jopt :auto) (%opt-explicit-true-p jopt)) (kebab->snake fname))
          ((stringp jopt) jopt)
          ((keywordp jopt) (kebab->snake jopt))
          (t (error "def-record ~S field ~S :json expects string, keyword, boolean, or :auto, got ~S"
                    type-name fname jopt))))))

  (defun %kebab-error-base (name prefix-opt)
    "Derive kebab prefix for `*Error` types handling Common Lisp's default `:UPCASE` reader."
    (let* ((raw-name (string-upcase (symbol-name name)))
           (len      (length raw-name))
           (ends-err (and (> len 5) (string= raw-name "ERROR" :start1 (- len 5)))))
      (values
       (if prefix-opt
           (string-upcase (princ-to-string prefix-opt))
           (if (and ends-err (not (char= (char raw-name (- len 6)) #\-)))
               (concatenate 'string (subseq raw-name 0 (- len 5)) "-ERROR")
               (camel->kebab name)))
       ends-err)))

  (defparameter *all-capability-keywords*
    '(:runtime :clock :blocking :cpu :cancellation :config :random :metrics
      :http-client :tracing :otel :sql :identity :html :web :cms :i18n))

  (defun %expand-capabilities-list (capabilities)
    (cond
      ((or (eq capabilities :all) (equal capabilities '(:all))) *all-capability-keywords*)
      ((null capabilities)    '(:runtime :cancellation))
      ((listp capabilities)   capabilities)
      (t (error "Expected capability keyword list or :all, got ~S" capabilities))))

  (defun %capability-spec->class-and-method (kw)
    (case kw
      (:runtime      (values 'effect:HasRuntime      'effect:runtime-handle  :rt))
      (:clock        (values 'effect:HasClock        'effect:clock-handle    :rt))
      (:blocking     (values 'effect:HasBlocking     'effect:blocking-handle :rt))
      (:cancellation (values 'effect:HasCancellation 'effect:env-cancellation :cancel))
      (:sql          (values 'effect:HasSql          'effect:sql-handle      :rt))
      (:identity     (values 'effect:HasIdentity     'effect:identity-handle :rt))
      (:html         (values 'effect:HasHtml         'effect:html-handle     :rt))
      (:web          (values 'effect:HasWeb          'effect:web-handle      :rt))
      (:cms          (values 'effect:HasCms          'effect:cms-handle      :rt))
      (:i18n         (values 'effect:HasI18n         'effect:i18n-handle     :rt))
      (:otel         (values 'effect:HasOtel         'effect:otel-handle     :rt))
      (:tracing      (values 'effect:HasTracing      'effect:tracing-handle  :rt))
      (:cpu          (values 'effect:HasCpu          'effect:cpu-handle      :rt))
      (:config       (values 'effect:HasConfig       'effect:config-handle   :rt))
      (:random       (values 'effect:HasRandom       'effect:random-handle   :rt))
      (:metrics      (values 'effect:HasMetrics      'effect:metrics-handle  :rt))
      (:http-client  (values 'effect:HasHttpClient   'effect:http-client-handle :rt))
      (otherwise     (error "Unknown capability keyword ~S in def-env" kw)))))

;;; 1. Hygienic Macro-Defining Macros (`defmacro/g!`, `defmacro!`) ------------

(defmacro defmacro/g! (name args &body body)
  "Define a hygienic macro with automatic `g!` gensyms (*Let Over Lambda* §3.5)."
  (%reject-mixed-optional-and-key name args)
  (let ((syms (remove-duplicates (remove-if-not #'g!-symbol-p (flatten-tree body)))))
    (multiple-value-bind (forms decls doc) (alexandria:parse-body body :documentation t)
      `(defmacro ,name ,args
         ,@(when doc (list doc))
         ,@decls
         (let ,(mapcar (lambda (s) `(,s (gensym ,(subseq (symbol-name s) 2)))) syms)
           ,@forms)))))

(defmacro defmacro! (name args &body body)
  "Define a hygienic macro with automatic `g!` gensyms and `o!` once-only evaluation (*LOL* §3.6)."
  (%reject-mixed-optional-and-key name args)
  (let* ((os (remove-duplicates (remove-if-not #'o!-symbol-p (flatten-tree args))))
         (gs (mapcar #'o!-symbol-to-g!-symbol os)))
    (multiple-value-bind (forms decls doc) (alexandria:parse-body body :documentation t)
      `(defmacro/g! ,name ,args
         ,@(when doc (list doc))
         ,@decls
         ,(if (null os)
              `(progn ,@forms)
              ``(let ,(mapcar #'list (list ,@gs) (list ,@os))
                  ,(progn ,@forms)))))))

;;; 2. Compile-Time Unit-Chaining DSL (`defunits`, *Let Over Lambda* §5.2) ----

(defmacro! defunits (macro-name base-unit &body unit-specs)
  "Define a compile-time unit-conversion macro folding `(macro-name quantity unit)` to exact integers."
  (let* ((all-pairs (cons (list base-unit 1) unit-specs))
         (resolved (mapcar (lambda (pair)
                             (let* ((u (first pair))
                                    (mult (%defunits-chaining u all-pairs nil)))
                               (cons (string-upcase (symbol-name u)) mult)))
                           all-pairs)))
    `(defmacro ,macro-name (quantity unit)
       (let* ((u-name (cond
                        ((symbolp unit) (string-upcase (symbol-name unit)))
                        ((stringp unit) (string-upcase unit))
                        (t (error "~S expects a static unit symbol, got ~S" ',macro-name unit))))
              (entry (assoc u-name ',resolved :test #'string=)))
         (unless entry
           (error "Unknown unit ~S for ~S (supported: ~{~A~^, ~})"
                  unit ',macro-name ',(mapcar #'car resolved)))
         (let ((mult (cdr entry)))
           (cond
             ((numberp quantity)
              (let ((val (* quantity mult)))
                (unless (and (integerp val) (>= val 0))
                  (error "~S produced non-integer/negative value ~S for (~S ~S ~S)"
                         ',macro-name val ',macro-name quantity unit))
                val))
             (t `(cl:* ,quantity ,mult))))))))

(defunits effect:bytes b
  (kb (1024 b))
  (mb (1024 kb))
  (gb (1024 mb)))

(defunits effect:seconds s
  (m (60 s))
  (h (60 m))
  (d (24 h)))

(defunits effect:ms ms
  (s (1000 ms))
  (m (60 s))
  (h (60 m))
  (d (24 h)))

;;; 2b. Typed Constant & Flat Option-Matching Macros (`def-const`, `cond-some`)

(defmacro! effect:def-const (name type-spec value &rest rest)
  "Define a typed top-level Coalton constant with invisible `(coalton:declare ...)` and optional docstring / `:export`:
     (def-const +seconds-per-minute+ :u64 60 \"SI seconds per minute.\")
     (def-const nav-items (:list NavItem) (make-list ...))"
  (unless (and (symbolp name) (not (keywordp name)))
    (error "def-const expects a non-keyword symbol name, got ~S" name))
  (let ((doc nil)
        (export-p :auto)
        (tail rest))
    (when (and tail (stringp (first tail)))
      (setf doc (pop tail)))
    (when tail
      (unless (and (= (length tail) 2) (eq (first tail) :export))
        (error "def-const ~S expects optional docstring and/or `:export <bool>`, got ~S" name rest))
      (setf export-p (second tail)))
    (let ((resolved-type (resolve-type-spec type-spec)))
      (%wrap-with-optional-export
       export-p (list name)
       `(coalton:coalton-toplevel
          (coalton:declare ,name ,resolved-type)
          (coalton:define ,name ,@(when doc (list doc)) ,value))))))

(defmacro! effect:cond-some (&rest clauses)
  "Flat Option-matching combinator eliminating nested `match`/`None` staircases (*Trivium* Sorites):
     (cond-some
       ((body (str:strip-prefix \"### \" ln)) (MdH3 body))
       ((body (str:strip-prefix \"## \"  ln)) (MdH2 body))
       (:else                                 (MdPara ln)))"
  (unless (and clauses (consp (car (last clauses))) (eq (caar (last clauses)) :else))
    (error "cond-some requires a final `(:else fallback)` clause, got ~S" clauses))
  (let* ((else-clause (car (last clauses)))
         (else-body   (rest else-clause))
         (init-form   (cond
                        ((null else-body) (error "cond-some :else clause requires a body expression"))
                        ((null (cdr else-body)) (first else-body))
                        (t `(coalton:progn ,@else-body))))
         (match-clauses (butlast clauses)))
    (reduce
     (lambda (clause acc)
       (unless (and (consp clause)
                    (consp (first clause))
                    (= (length (first clause)) 2)
                    (symbolp (caar clause))
                    (consp (rest clause)))
         (error "cond-some clause must be `((var opt-expr) body ...)`, got ~S" clause))
       (let* ((var  (caar clause))
              (expr (cadar clause))
              (body (if (null (cddr clause))
                        (second clause)
                        `(coalton:progn ,@(rest clause)))))
         `(coalton:match ,expr
            ((coalton-prelude:Some ,var) ,body)
            ((coalton-prelude:None)      ,acc))))
     match-clauses
     :from-end t
     :initial-value init-form)))

;;; 3. Concise Typed Function Macro (`effect:def-fn`) -------------------------

(defmacro! effect:def-fn (name sig &body body)
  "Define a typed Coalton function with inline signature (accepting Malli keyword types
   like `:i64`, `:string`, `:bool`, `(:opt T)`, `(:list T)`) and invisible `(coalton:declare ...)`.
   Supports `:constraints (...)` and optional `:export cl:t`."
  (unless (symbolp name)
    (error "def-fn expects a symbol name, got ~S" name))
  (let ((constraints nil)
        (export-p :auto)
        (rest sig)
        (fn-body body))
    (loop while (and (consp rest) (keywordp (car rest))) do
      (case (car rest)
        (:constraints (setf constraints (second rest) rest (cddr rest)))
        (:export      (setf export-p (second rest) rest (cddr rest)))
        (otherwise    (error "Unknown option ~S in def-fn ~S signature" (car rest) name))))
    (when (and (consp fn-body) (eq (car fn-body) :export))
      (setf export-p (second fn-body)
            fn-body (cddr fn-body)))
    (let ((arrow-pos (position-if (lambda (x) (and (symbolp x) (string= (symbol-name x) "->"))) rest)))
      (unless (and arrow-pos (= (+ arrow-pos 2) (length rest)))
        (error "def-fn ~S expects `((arg Type) ... -> ReturnType)`, got ~S" name sig))
      (let* ((param-specs (subseq rest 0 arrow-pos))
             (ret-type    (resolve-type-spec (nth (1+ arrow-pos) rest)))
             (param-names (mapcar (lambda (p)
                                    (unless (and (consp p) (= (length p) 2) (symbolp (first p)))
                                      (error "def-fn ~S parameter must be `(name Type)`, got ~S" name p))
                                    (first p))
                                  param-specs))
             (param-types (mapcar (lambda (p) (resolve-type-spec (second p))) param-specs))
             (full-sig (%build-coalton-fn-sig constraints param-types ret-type
                                              (or (symbol-package name) *package*))))
        (%wrap-with-optional-export
         export-p (list name)
         `(coalton:coalton-toplevel
            (coalton:declare ,name ,full-sig)
            (coalton:define (,name ,@param-names) ,@fn-body)))))))

;;; 4. Nominal Univocal ID Macro (`effect:def-id`) ----------------------------

(defmacro! effect:def-id (name raw-type &key prefix (raw :auto) (str :auto) from-identity
                                             (sealed nil) (eq t) (ord t)
                                             (sql :auto) (html :auto) (json t)
                                             (export :auto))
  "Define a nominal Coalton ID type preventing equivocation across identifiers.
   Supports `:sealed t` (private `%<Name>` constructor), `:from-identity t` / custom fn name,
   `:u64` / `:i64` / `:string` base types, `Eq`/`Ord`, raw unwrapper, string formatter,
   `JsonFieldEncode`, and (when loaded) `ToSqlParam`/`ToSqlParams`/`FromSqlCell`/`RowDecoder`/`HtmlText`/`I18nArg`."
  (unless (symbolp name)
    (error "def-id expects a symbol type name, got ~S" name))
  (let* ((pkg        (or (symbol-package name) *package*))
         (raw-type   (resolve-type-spec raw-type))
         (kebab      (if prefix (string-upcase (princ-to-string prefix)) (camel->kebab name)))
         (sealed-p   (opt-true-p sealed))
         (ctor-sym   (if sealed-p (symb-in pkg "%" name) name))
         (raw-fn     (cond ((eq raw :auto) (symb-in pkg kebab "-RAW"))
                           ((%opt-explicit-true-p raw) (symb-in pkg kebab "-RAW"))
                           ((opt-true-p raw) raw)
                           (t nil)))
         (str-fn     (cond ((eq str :auto) (symb-in pkg kebab "-STR"))
                           ((%opt-explicit-true-p str) (symb-in pkg kebab "-STR"))
                           ((opt-true-p str) str)
                           (t nil)))
         (from-id-fn (cond ((not (opt-true-p from-identity)) nil)
                           ((%opt-explicit-true-p from-identity) (symb-in pkg kebab "-FROM-IDENTITY"))
                           ((symbolp from-identity) from-identity)
                           (t (error "def-id ~S :from-identity expects boolean or symbol, got ~S" name from-identity))))
         (raw-name   (if (symbolp raw-type) (string-upcase (symbol-name raw-type)) ""))
         (is-i64     (string= raw-name "I64"))
         (is-u64     (string= raw-name "U64"))
         (is-str     (string= raw-name "STRING"))
         (derives    (append (when (opt-true-p eq) '(coalton-prelude:Eq))
                             (when (opt-true-p ord) '(coalton-prelude:Ord))))
         (sql-on     (cond ((eq sql :auto) (not (null (find-package "EFFECT-SQL")))) (t (opt-true-p sql))))
         (html-on    (cond ((eq html :auto) (not (null (find-package "EFFECT-HTML")))) (t (opt-true-p html))))
         (json-on    (opt-true-p json))
         (forms      nil))
    (when derives
      (push `(coalton:derive ,@derives) forms))
    (push `(coalton:define-type ,name (,ctor-sym ,raw-type)) forms)
    (when raw-fn
      (push `(coalton:declare ,raw-fn (,name coalton:-> ,raw-type)) forms)
      (push `(coalton:define (,raw-fn (,ctor-sym ,g!v)) ,g!v) forms))
    (when str-fn
      (push `(coalton:declare ,str-fn (,name coalton:-> coalton:String)) forms)
      (push `(coalton:define (,str-fn (,ctor-sym ,g!v))
               ,(cond (is-str g!v)
                      (is-i64 `(effect:i64->string ,g!v))
                      (is-u64 `(effect:u64->string ,g!v))
                      (t `(coalton-prelude:into ,g!v))))
            forms))
    (when from-id-fn
      (let ((id-uid     (%require-pkg-sym "EFFECT-SERVER-IDENTITY" "IDENTITYUSERID" "def-id :from-identity"))
            (id-uid-raw (%require-pkg-sym "EFFECT-SERVER-IDENTITY" "IDENTITY-USER-ID-RAW" "def-id :from-identity")))
        (push `(coalton:declare ,from-id-fn (,id-uid coalton:-> ,name)) forms)
        (push `(coalton:define (,from-id-fn ,g!iuid) (,ctor-sym (,id-uid-raw ,g!iuid))) forms)))
    (when json-on
      (push `(coalton:define-instance (effect:JsonFieldEncode ,name)
               (coalton:define (effect:json-write-field ,g!w ,g!k (,ctor-sym ,g!v))
                 (effect:json-write-field ,g!w ,g!k ,g!v)))
            forms))
    (when sql-on
      (let ((to-param-cls   (%require-pkg-sym "EFFECT-SQL" "TOSQLPARAM" "def-id :sql"))
            (to-param-fn    (%require-pkg-sym "EFFECT-SQL" "TO-SQL-PARAM" "def-id :sql"))
            (to-params-cls  (%require-pkg-sym "EFFECT-SQL" "TOSQLPARAMS" "def-id :sql"))
            (to-params-fn   (%require-pkg-sym "EFFECT-SQL" "TO-SQL-PARAMS" "def-id :sql"))
            (from-param-fn  (%require-pkg-sym "EFFECT-SQL" "SQL-PARAMS-FROM-PARAM" "def-id :sql"))
            (from-cell-cls  (%require-pkg-sym "EFFECT-SQL" "FROMSQLCELL" "def-id :sql"))
            (from-cell-fn   (%require-pkg-sym "EFFECT-SQL" "FROM-SQL-CELL" "def-id :sql"))
            (row-dec-cls    (%require-pkg-sym "EFFECT-SQL" "ROWDECODER" "def-id :sql"))
            (decode-row-fn  (%require-pkg-sym "EFFECT-SQL" "DECODE-ROW" "def-id :sql"))
            (sql-row-get-fn (%require-pkg-sym "EFFECT-SQL" "SQL-ROW-GET" "def-id :sql"))
            (sql-int64-ctor (when (or is-i64 is-u64) (%require-pkg-sym "EFFECT-SQL" "SQLINT64" "def-id :sql")))
            (sql-text-ctor  (when is-str (%require-pkg-sym "EFFECT-SQL" "SQLTEXT" "def-id :sql")))
            (sql-err-ty     (when is-u64 (%require-pkg-sym "EFFECT-SQL" "SQLERROR" "def-id :sql")))
            (sql-dec-err    (when is-u64 (%require-pkg-sym "EFFECT-SQL" "SQLDECODEERROR" "def-id :sql"))))
        (push `(coalton:define-instance (,to-param-cls ,name)
                 (coalton:define (,to-param-fn (,ctor-sym ,g!v))
                   ,(cond
                      (is-i64 `(,sql-int64-ctor ,g!v))
                      (is-str `(,sql-text-ctor ,g!v))
                      (is-u64
                       `(,sql-int64-ctor
                         (coalton:lisp (coalton:-> coalton:I64) (,g!v)
                           (cl:if (cl:typep ,g!v '(cl:signed-byte 64))
                                  ,g!v
                                  (cl:error "SQL I64 overflow encoding ~A value ~D (> 2^63-1)" ',name ,g!v)))))
                      (t `(,to-param-fn ,g!v)))))
              forms)
        (push `(coalton:define-instance (,to-params-cls ,name)
                 (coalton:define (,to-params-fn ,g!x) (,from-param-fn ,g!x)))
              forms)
        (if is-u64
            (push `(coalton:define-instance (,from-cell-cls ,name)
                     (coalton:define (,from-cell-fn ,g!c)
                       (coalton:do
                         (,g!n coalton:<- (coalton:the (coalton-prelude:Result ,sql-err-ty coalton:I64)
                                                       (,from-cell-fn ,g!c)))
                         (coalton:if (coalton-prelude:>= ,g!n 0)
                                     (coalton-prelude:Ok
                                      (,ctor-sym (coalton:lisp (coalton:-> coalton:U64) (,g!n) ,g!n)))
                                     (coalton-prelude:Err
                                      (,sql-dec-err ,(format nil "Expected non-negative INTEGER SQL cell for ~A" name)))))))
                  forms)
            (push `(coalton:define-instance (,from-cell-cls ,name)
                     (coalton:define (,from-cell-fn ,g!c)
                       (coalton-prelude:map ,ctor-sym (,from-cell-fn ,g!c))))
                  forms))
        (push `(coalton:define-instance (,row-dec-cls ,name)
                 (coalton:define (,decode-row-fn ,g!r) (,sql-row-get-fn 0 ,g!r)))
              forms)))
    (when html-on
      (let ((html-text-cls (%require-pkg-sym "EFFECT-HTML" "HTMLTEXT" "def-id :html"))
            (html-text-fn  (%require-pkg-sym "EFFECT-HTML" "HTML-TEXT-VALUE" "def-id :html"))
            (i18n-arg-cls  (%maybe-pkg-sym "EFFECT-HTML" "I18NARG"))
            (i18n-arg-fn   (%maybe-pkg-sym "EFFECT-HTML" "I18N-ARG-STR")))
        (push `(coalton:define-instance (,html-text-cls ,name)
                 (coalton:define (,html-text-fn ,g!s (,ctor-sym ,g!v))
                   (,html-text-fn ,g!s ,g!v)))
              forms)
        (when (and i18n-arg-cls i18n-arg-fn)
          (push `(coalton:define-instance (,i18n-arg-cls ,name)
                   (coalton:define (,i18n-arg-fn (,ctor-sym ,g!v))
                     (,i18n-arg-fn ,g!v)))
                forms))))
    (%wrap-with-optional-export
     export (list name raw-fn str-fn from-id-fn)
     `(coalton:coalton-toplevel ,@(nreverse forms)))))

;;; 5. Closed Exhaustive Enum Macro (`effect:def-enum`) -----------------------

(defmacro! effect:def-enum (name options &body variants)
  "Define a closed Coalton enum ADT with bidirectional string/keyword wire codecs,
   optional integer/FFI `:code` / `:ffi-code` codecs, `:ord t`, JSON, SQL, HTML,
   `I18nArg`, and optional `:next` state-transition function codecs.
   Syntax:
     (def-enum OrderStatus
       (:error (CafeError CafeInvalidInput)
        :transition-error (CafeError CafeInvalidStateTransition))
       (OrderPending   :pending   :next OrderPreparing)
       (OrderPreparing :preparing :next OrderReady)
       (OrderReady     :ready     :next OrderCompleted)
       (OrderCompleted :completed))
     (def-enum SqlTxMode (:prefix sql-tx-mode :code-type :u32)
       (TxConcurrent \"BEGIN CONCURRENT\" :code ffi:+mandrill-sql-tx-concurrent+) ...)"
  (unless (and (symbolp name) (listp options) (consp variants))
    (error "def-enum expects `(def-enum Name (options...) (Variant [\"wire\" | :wire] [:code N] [:next NextVariant]) ...)`"))
  (let* ((pkg            (or (symbol-package name) *package*))
         (kebab          (camel->kebab name))
         (prefix         (getf options :prefix kebab))
         (ord-p          (opt-true-p (getf options :ord nil)))
         (code-type      (resolve-type-spec (getf options :code-type :u32)))
         (to-str-opt     (getf options :to-string :auto))
         (from-str-opt   (getf options :from-string :auto))
         (code-fn-opt    (if (member :code-fn options)
                             (getf options :code-fn)
                             (getf options :to-code :auto)))
         (from-code-opt  (getf options :from-code :auto))
         (next-fn-opt    (getf options :next-fn))
         (err-opt        (getf options :error))
         (err-type       (or (getf options :error-type) (when (consp err-opt) (first err-opt))))
         (err-ctor       (if (consp err-opt) (second err-opt) err-opt))
         (tr-err-opt     (getf options :transition-error))
         (tr-err-type    (when (consp tr-err-opt) (first tr-err-opt)))
         (tr-err-ctor    (when (consp tr-err-opt) (second tr-err-opt)))
         (export-p       (getf options :export :auto))
         (sql-opt        (getf options :sql :auto))
         (html-opt       (getf options :html :auto))
         (json-opt       (getf options :json :auto))
         (parsed         (mapcar
                          (lambda (v)
                            (unless (and (consp v) (symbolp (first v)))
                              (error "def-enum ~S variant must be `(Ctor [wire] [:code N] [:next Next])`, got ~S" name v))
                            (let ((ctor (first v))
                                  (rest (cdr v))
                                  (wire nil)
                                  (next-ctor nil)
                                  (has-code nil)
                                  (code-val nil))
                              (cond
                                ((and rest (stringp (car rest)))
                                 (setf wire (pop rest)))
                                ((and rest (keywordp (car rest))
                                      (not (member (car rest) '(:next :code) :test #'eq)))
                                 (setf wire (string-downcase (symbol-name (pop rest))))))
                              (unless (evenp (length rest))
                                (error "def-enum ~S variant ~S options must be a keyword plist, got ~S" name ctor rest))
                              (loop while rest do
                                (let ((k (pop rest)) (val (pop rest)))
                                  (case k
                                    (:next
                                     (unless (symbolp val)
                                       (error "def-enum ~S variant ~S :next expects a variant symbol, got ~S" name ctor val))
                                     (setf next-ctor val))
                                    (:code
                                     (setf has-code t
                                           code-val (%eval-int-const val (format nil "def-enum ~A variant ~A ~S" name ctor k))))
                                    (otherwise
                                     (error "def-enum ~S variant ~S invalid option ~S (allowed: :next :code)"
                                            name ctor k)))))
                              (unless (or wire has-code)
                                (error "def-enum ~S variant ~S must specify a wire string/keyword and/or :code" name ctor))
                              (list :ctor ctor :wire wire :has-code has-code :code code-val :next next-ctor)))
                          variants))
         (ctors          (mapcar (lambda (p) (getf p :ctor)) parsed))
         (has-wire       (some (lambda (p) (not (null (getf p :wire)))) parsed))
         (has-code       (some (lambda (p) (getf p :has-code)) parsed))
         (has-next       (or (opt-true-p next-fn-opt) (some (lambda (p) (getf p :next)) parsed)))
         (to-str-fn      (when has-wire
                           (cond ((eq to-str-opt :auto) (symb-in pkg prefix "->STRING"))
                                 ((%opt-explicit-true-p to-str-opt) (symb-in pkg prefix "->STRING"))
                                 ((opt-true-p to-str-opt) to-str-opt)
                                 (t nil))))
         (from-str-fn    (when has-wire
                           (cond ((eq from-str-opt :auto) (symb-in pkg prefix "-FROM-STRING"))
                                 ((%opt-explicit-true-p from-str-opt) (symb-in pkg prefix "-FROM-STRING"))
                                 ((opt-true-p from-str-opt) from-str-opt)
                                 (t nil))))
         (code-fn        (when has-code
                           (cond ((eq code-fn-opt :auto) (symb-in pkg prefix "-CODE"))
                                 ((%opt-explicit-true-p code-fn-opt) (symb-in pkg prefix "-CODE"))
                                 ((opt-true-p code-fn-opt) code-fn-opt)
                                 (t nil))))
         (from-code-fn   (when has-code
                           (cond ((eq from-code-opt :auto) (symb-in pkg prefix "-FROM-CODE"))
                                 ((%opt-explicit-true-p from-code-opt) (symb-in pkg prefix "-FROM-CODE"))
                                 ((opt-true-p from-code-opt) from-code-opt)
                                 (t nil))))
         (next-fn        (when has-next
                           (if (and next-fn-opt (not (%opt-explicit-true-p next-fn-opt)))
                               next-fn-opt
                               (symb-in pkg prefix "-NEXT"))))
         (sql-on         (cond ((not has-wire)
                                (when (and (not (eq sql-opt :auto)) (opt-true-p sql-opt))
                                  (error "def-enum ~S :sql t requires string/keyword wire values on all variants" name))
                                nil)
                               ((eq sql-opt :auto) (not (null (find-package "EFFECT-SQL"))))
                               (t (opt-true-p sql-opt))))
         (html-on        (cond ((not has-wire)
                                (when (and (not (eq html-opt :auto)) (opt-true-p html-opt))
                                  (error "def-enum ~S :html t requires string/keyword wire values on all variants" name))
                                nil)
                               ((eq html-opt :auto) (not (null (find-package "EFFECT-HTML"))))
                               (t (opt-true-p html-opt))))
         (json-on        (cond ((not has-wire)
                                (when (and (not (eq json-opt :auto)) (opt-true-p json-opt))
                                  (error "def-enum ~S :json t requires string/keyword wire values on all variants" name))
                                nil)
                               ((eq json-opt :auto) t)
                               (t (opt-true-p json-opt))))
         (derives        (append '(coalton-prelude:Eq) (when ord-p '(coalton-prelude:Ord))))
         (forms          nil))
    (when has-wire
      (unless (every (lambda (p) (getf p :wire)) parsed)
        (error "def-enum ~S: either all variants or no variants must specify a wire string/keyword" name)))
    (when has-code
      (unless (every (lambda (p) (getf p :has-code)) parsed)
        (error "def-enum ~S: either all variants or no variants must specify :code/:ffi-code" name))
      (let ((seen (make-hash-table :test 'eql)))
        (dolist (p parsed)
          (let ((c (getf p :code)))
            (when (gethash c seen)
              (error "def-enum ~S: duplicate :code ~D on variants ~S and ~S"
                     name c (gethash c seen) (getf p :ctor)))
            (setf (gethash c seen) (getf p :ctor))))))
    (dolist (p parsed)
      (let ((nxt (getf p :next)))
        (when (and nxt (not (member nxt ctors :test #'eq)))
          (error "def-enum ~S variant ~S :next target ~S is not a declared variant (~S)"
                 name (getf p :ctor) nxt ctors))))
    (push '(coalton:repr :enum) forms)
    (push `(coalton:derive ,@derives) forms)
    (push `(coalton:define-type ,name ,@ctors) forms)
    ;; `->string`
    (when to-str-fn
      (push `(coalton:declare ,to-str-fn (,name coalton:-> coalton:String)) forms)
      (push `(coalton:define (,to-str-fn ,g!st)
               (coalton:match ,g!st
                 ,@(mapcar (lambda (p) `((,(getf p :ctor)) ,(getf p :wire))) parsed)))
            forms))
    ;; `-from-string`
    (when from-str-fn
      (cond
        ((and err-type err-ctor)
         (push `(coalton:declare ,from-str-fn (coalton:String coalton:-> (coalton-prelude:Result ,err-type ,name))) forms)
         (push `(coalton:define (,from-str-fn ,g!raw)
                  (coalton:cond
                    ,@(mapcar (lambda (p)
                                `((coalton-prelude:== ,g!raw ,(getf p :wire))
                                  (coalton-prelude:Ok ,(getf p :ctor))))
                              parsed)
                    (coalton:True
                     (coalton-prelude:Err
                      (,err-ctor (effect:cat ,(format nil "Unknown ~A: " name) ,g!raw))))))
               forms))
        (t
         (push `(coalton:declare ,from-str-fn (coalton:String coalton:-> (coalton-prelude:Optional ,name))) forms)
         (push `(coalton:define (,from-str-fn ,g!raw)
                  (coalton:cond
                    ,@(mapcar (lambda (p)
                                `((coalton-prelude:== ,g!raw ,(getf p :wire))
                                  (coalton-prelude:Some ,(getf p :ctor))))
                              parsed)
                    (coalton:True coalton-prelude:None)))
               forms))))
    ;; `-code`
    (when code-fn
      (push `(coalton:declare ,code-fn (,name coalton:-> ,code-type)) forms)
      (push `(coalton:define (,code-fn ,g!st)
               (coalton:match ,g!st
                 ,@(mapcar (lambda (p) `((,(getf p :ctor)) ,(getf p :code))) parsed)))
            forms))
    ;; `-from-code`
    (when from-code-fn
      (cond
        ((and err-type err-ctor)
         (push `(coalton:declare ,from-code-fn (,code-type coalton:-> (coalton-prelude:Result ,err-type ,name))) forms)
         (push `(coalton:define (,from-code-fn ,g!code)
                  (coalton:cond
                    ,@(mapcar (lambda (p)
                                `((coalton-prelude:== ,g!code ,(getf p :code))
                                  (coalton-prelude:Ok ,(getf p :ctor))))
                              parsed)
                    (coalton:True
                     (coalton-prelude:Err
                      (,err-ctor
                       (coalton:lisp (coalton:-> coalton:String) (,g!code)
                         (cl:format cl:nil ,(format nil "Unknown ~A code: ~~D" name) ,g!code)))))))
               forms))
        (t
         (push `(coalton:declare ,from-code-fn (,code-type coalton:-> (coalton-prelude:Optional ,name))) forms)
         (push `(coalton:define (,from-code-fn ,g!code)
                  (coalton:cond
                    ,@(mapcar (lambda (p)
                                `((coalton-prelude:== ,g!code ,(getf p :code))
                                  (coalton-prelude:Some ,(getf p :ctor))))
                              parsed)
                    (coalton:True coalton-prelude:None)))
               forms))))
    ;; Optional `-next` state-transition function
    (when next-fn
      (if (and tr-err-type tr-err-ctor)
          (progn
            (push `(coalton:declare ,next-fn (,name coalton:-> (coalton-prelude:Result ,tr-err-type ,name))) forms)
            (push `(coalton:define (,next-fn ,g!cur)
                     (coalton:match ,g!cur
                       ,@(mapcar (lambda (p)
                                   (if (getf p :next)
                                       `((,(getf p :ctor)) (coalton-prelude:Ok ,(getf p :next)))
                                       `((,(getf p :ctor))
                                         (coalton-prelude:Err
                                          (,tr-err-ctor ,(format nil "Cannot advance terminal ~A: ~A"
                                                                 name (or (getf p :wire) (getf p :ctor))))))))
                                 parsed)))
                  forms))
          (progn
            (push `(coalton:declare ,next-fn (,name coalton:-> (coalton-prelude:Optional ,name))) forms)
            (push `(coalton:define (,next-fn ,g!cur)
                     (coalton:match ,g!cur
                       ,@(mapcar (lambda (p)
                                   (if (getf p :next)
                                       `((,(getf p :ctor)) (coalton-prelude:Some ,(getf p :next)))
                                       `((,(getf p :ctor)) coalton-prelude:None)))
                                 parsed)))
                  forms))))
    (when (and json-on to-str-fn)
      (push `(coalton:define-instance (effect:JsonFieldEncode ,name)
               (coalton:define (effect:json-write-field ,g!w ,g!k ,g!v)
                 (effect:json-writer-field-str ,g!w ,g!k (,to-str-fn ,g!v))))
            forms))
    (when (and html-on to-str-fn)
      (let ((html-text-cls (%require-pkg-sym "EFFECT-HTML" "HTMLTEXT" "def-enum :html"))
            (html-text-fn  (%require-pkg-sym "EFFECT-HTML" "HTML-TEXT-VALUE" "def-enum :html"))
            (i18n-arg-cls  (%maybe-pkg-sym "EFFECT-HTML" "I18NARG"))
            (i18n-arg-fn   (%maybe-pkg-sym "EFFECT-HTML" "I18N-ARG-STR")))
        (push `(coalton:define-instance (,html-text-cls ,name)
                 (coalton:define (,html-text-fn ,g!s ,g!v)
                   (,html-text-fn ,g!s (,to-str-fn ,g!v))))
              forms)
        (when (and i18n-arg-cls i18n-arg-fn)
          (push `(coalton:define-instance (,i18n-arg-cls ,name)
                   (coalton:define (,i18n-arg-fn ,g!v) (,to-str-fn ,g!v)))
                forms))))
    (when (and sql-on to-str-fn from-str-fn)
      (let ((to-param-cls  (%require-pkg-sym "EFFECT-SQL" "TOSQLPARAM" "def-enum :sql"))
            (to-param-fn   (%require-pkg-sym "EFFECT-SQL" "TO-SQL-PARAM" "def-enum :sql"))
            (to-params-cls (%require-pkg-sym "EFFECT-SQL" "TOSQLPARAMS" "def-enum :sql"))
            (to-params-fn  (%require-pkg-sym "EFFECT-SQL" "TO-SQL-PARAMS" "def-enum :sql"))
            (from-param-fn (%require-pkg-sym "EFFECT-SQL" "SQL-PARAMS-FROM-PARAM" "def-enum :sql"))
            (from-cell-cls (%require-pkg-sym "EFFECT-SQL" "FROMSQLCELL" "def-enum :sql"))
            (from-cell-fn  (%require-pkg-sym "EFFECT-SQL" "FROM-SQL-CELL" "def-enum :sql"))
            (sql-text-ctor (%require-pkg-sym "EFFECT-SQL" "SQLTEXT" "def-enum :sql"))
            (sql-dec-err   (%require-pkg-sym "EFFECT-SQL" "SQLDECODEERROR" "def-enum :sql")))
        (push `(coalton:define-instance (,to-param-cls ,name)
                 (coalton:define (,to-param-fn ,g!v) (,sql-text-ctor (,to-str-fn ,g!v))))
              forms)
        (push `(coalton:define-instance (,to-params-cls ,name)
                 (coalton:define (,to-params-fn ,g!x) (,from-param-fn ,g!x)))
              forms)
        (push `(coalton:define-instance (,from-cell-cls ,name)
                 (coalton:define (,from-cell-fn ,g!c)
                   (coalton:do
                     (,g!txt coalton:<- (,from-cell-fn ,g!c))
                     ,(if (and err-type err-ctor)
                          `(coalton:match (,from-str-fn ,g!txt)
                             ((coalton-prelude:Ok ,g!ok) (coalton-prelude:Ok ,g!ok))
                             ((coalton-prelude:Err coalton:_)
                              (coalton-prelude:Err (,sql-dec-err (effect:cat ,(format nil "Invalid ~A cell: " name) ,g!txt)))))
                          `(coalton:match (,from-str-fn ,g!txt)
                             ((coalton-prelude:Some ,g!ok) (coalton-prelude:Ok ,g!ok))
                             ((coalton-prelude:None)
                              (coalton-prelude:Err (,sql-dec-err (effect:cat ,(format nil "Invalid ~A cell: " name) ,g!txt)))))))))
              forms)))
    (%wrap-with-optional-export
     export-p (list* name to-str-fn from-str-fn code-fn from-code-fn next-fn ctors)
     `(coalton:coalton-toplevel ,@(nreverse forms)))))

;;; 6. Closed Domain Error ADT Macro (`effect:def-domain-error`) --------------

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %resolve-http-status-mer-ctor (http name)
    "Map an HTTP status integer or keyword to the `#:mer` `MerError` constructor symbol name."
    (case http
      ((400 :bad-request)           "HTTPBADREQUEST")
      ((401 :unauthorized)          "HTTPUNAUTHORIZED")
      ((403 :forbidden)             "HTTPFORBIDDEN")
      ((404 :not-found)             "HTTPNOTFOUND")
      ((405 :method-not-allowed)    "HTTPMETHODNOTALLOWED")
      ((409 :conflict)              "HTTPCONFLICT")
      ((413 :payload-too-large)     "HTTPPAYLOADTOOLARGE")
      ((422 :unprocessable-entity)  "HTTPUNPROCESSABLEENTITY")
      ((500 :internal-server-error) "HTTPINTERNALSERVERERROR")
      ((503 :service-unavailable)   "HTTPSERVICEUNAVAILABLE")
      (otherwise (error "Unsupported :http status ~S in def-domain-error ~S" http name))))

  (defun %domain-error-msg-expr (payloads vars custom-msg)
    (cond
      ((null payloads)
       (or custom-msg ""))
      ((null (cdr payloads))
       (let* ((v0 (first vars))
              (p0 (first payloads))
              (s0 (if (eq p0 'coalton:String) v0 `(effect:error-message ,v0))))
         (if custom-msg `(effect:cat ,custom-msg ,s0) s0)))
      (t
       (let ((parts (loop for p in payloads
                          for v in vars
                          for first-p = t then nil
                          for s = (if (eq p 'coalton:String) v `(effect:error-message ,v))
                          unless first-p collect ": "
                          collect s)))
         (if custom-msg
             `(effect:cat ,custom-msg ,@parts)
             `(effect:cat ,@parts)))))))

(defmacro! effect:def-domain-error (name options &body variants)
  "Define a closed domain error ADT with exhaustive message extractor, `HasErrorMessage`,
   and optional MER HTTP mapping. Omitted variant payload defaults to `:string`.
   Accepts integer HTTP codes (`400..503`) or keywords (`:not-found`, `:conflict`, ...).
   When `:to-mer-fn` is omitted and any variant carries `:http`, auto-names `<base>->mer-error`
   (or `<kebab>-error->mer-error` if type does not end in `Error`).
   Syntax:
     (def-domain-error CafeError ()
       (CafeNotFound               :http :not-found)
       (CafeInvalidStateTransition :http :conflict)
       (CafeInvalidInput           :string :http 400)
       (CafeForbidden              :http :forbidden))"
  (unless (and (symbolp name) (listp options) (consp variants))
    (error "def-domain-error expects `(def-domain-error Name (options...) (Ctor [PayloadType ...] [:http code]) ...)`"))
  (multiple-value-bind (kebab ends-err) (%kebab-error-base name (getf options :prefix))
    (let* ((pkg         (or (symbol-package name) *package*))
           (has-msg-opt (member :message-fn options :test #'eq))
           (msg-opt     (getf options :message-fn))
           (msg-fn      (cond
                          ((not has-msg-opt) (symb-in pkg kebab "-MESSAGE"))
                          ((not (opt-true-p msg-opt)) nil)
                          ((%opt-explicit-true-p msg-opt) (symb-in pkg kebab "-MESSAGE"))
                          (t msg-opt)))
           (has-mer-opt (member :to-mer-fn options :test #'eq))
           (mer-opt     (getf options :to-mer-fn))
           (export-p    (getf options :export :auto))
           (eq-opt      (opt-true-p (getf options :eq t)))
           (variant-opt-kws '(:http :unit :message :payload))
           (parsed      (mapcar
                         (lambda (v)
                           (unless (and (consp v) (symbolp (first v)))
                             (error "def-domain-error ~S variant must be `(Ctor [PayloadType ...] [:http code])`, got ~S" name v))
                           (let ((ctor (first v))
                                 (rest (cdr v))
                                 (payloads nil)
                                 (is-unit nil)
                                 (custom-msg nil)
                                 (http nil))
                             ;; Collect leading positional payload type specs before variant option keywords
                             (loop while (and rest (not (member (car rest) variant-opt-kws :test #'eq))) do
                               (push (resolve-type-spec (pop rest)) payloads))
                             (setf payloads (nreverse payloads))
                             (unless (evenp (length rest))
                               (error "def-domain-error ~S variant ~S options must be a keyword plist, got ~S" name ctor rest))
                             (loop while rest do
                               (let ((k (pop rest)) (val (pop rest)))
                                 (case k
                                   (:http    (setf http val))
                                   (:unit    (setf is-unit (opt-true-p val)))
                                   (:message (setf custom-msg val))
                                   (:payload
                                    (if (opt-true-p val)
                                        (setf payloads (list (resolve-type-spec val)))
                                        (setf is-unit t payloads nil)))
                                   (otherwise (error "Unknown def-domain-error variant option ~S" k)))))
                             (when (and (null payloads) (not is-unit))
                               (setf payloads (list 'coalton:String)))
                             (list :ctor ctor :payloads payloads :message custom-msg :http http)))
                         variants))
           (any-http    (some (lambda (p) (not (null (getf p :http)))) parsed))
           (auto-mer-fn (if ends-err
                            (symb-in pkg kebab "->MER-ERROR")
                            (symb-in pkg kebab "-ERROR->MER-ERROR")))
           (to-mer-fn   (cond
                          (has-mer-opt
                           (cond
                             ((not (opt-true-p mer-opt)) nil)
                             ((%opt-explicit-true-p mer-opt) auto-mer-fn)
                             (t mer-opt)))
                          (any-http auto-mer-fn)
                          (t nil)))
           (forms nil))
      (when eq-opt (push '(coalton:derive coalton-prelude:Eq) forms))
      (push `(coalton:define-type ,name
               ,@(mapcar (lambda (p)
                           (let ((ps (getf p :payloads)))
                             (if ps
                                 `(,(getf p :ctor) ,@ps)
                                 (getf p :ctor))))
                         parsed))
            forms)
      (when msg-fn
        (push `(coalton:declare ,msg-fn (,name coalton:-> coalton:String)) forms)
        (push `(coalton:define (,msg-fn ,g!e)
                 (coalton:match ,g!e
                   ,@(mapcar (lambda (p)
                               (let* ((ps   (getf p :payloads))
                                      (vars (loop for i from 0 below (length ps)
                                                  collect (gensym (format nil "P~D-" i))))
                                      (cmsg (or (getf p :message)
                                                (when (null ps)
                                                  (string-downcase (symbol-name (getf p :ctor)))))))
                                 `((,(getf p :ctor) ,@vars)
                                   ,(%domain-error-msg-expr ps vars cmsg))))
                             parsed)))
              forms)
        (push `(coalton:define-instance (effect:HasErrorMessage ,name)
                 (coalton:define (effect:error-message ,g!e) (,msg-fn ,g!e)))
              forms))
      (when to-mer-fn
        (let ((mer-err-ty (%require-pkg-sym "MER" "MERERROR" "def-domain-error :to-mer-fn"))
              (dsl-pkg    (find-package "MER/DSL")))
          (push `(coalton:declare ,to-mer-fn (,name coalton:-> ,mer-err-ty)) forms)
          (push `(coalton:define (,to-mer-fn ,g!e)
                   (coalton:match ,g!e
                     ,@(mapcar (lambda (p)
                                 (let* ((http (or (getf p :http) :bad-request))
                                        (mer-ctor-name (%resolve-http-status-mer-ctor http name))
                                        (mer-ctor (%require-pkg-sym "MER" mer-ctor-name "def-domain-error :to-mer-fn"))
                                        (ps   (getf p :payloads))
                                        (vars (loop for i from 0 below (length ps)
                                                    collect (gensym (format nil "P~D-" i))))
                                        (cmsg (or (getf p :message)
                                                  (when (null ps)
                                                    (string-downcase (symbol-name (getf p :ctor)))))))
                                   `((,(getf p :ctor) ,@vars)
                                     (,mer-ctor ,(%domain-error-msg-expr ps vars cmsg)))))
                               parsed)))
                forms)
          (when (and (opt-true-p (getf options :into-mer-error t)) dsl-pkg)
            (let ((into-cls (find-symbol "INTOMERERROR" dsl-pkg))
                  (into-fn  (find-symbol "INTO-MER-ERROR" dsl-pkg)))
              (when (and into-cls into-fn)
                (push `(coalton:define-instance (,into-cls ,name)
                         (coalton:define (,into-fn ,g!e) (,to-mer-fn ,g!e)))
                      forms))))))
      (%wrap-with-optional-export
       export-p (list* name msg-fn to-mer-fn (mapcar (lambda (p) (getf p :ctor)) parsed))
       `(coalton:coalton-toplevel ,@(nreverse forms))))))

;;; 6b. FFI Status-Code Error ADT Macro (`effect:def-status-error`) -----------

(defmacro! effect:def-status-error (name options &body entries)
  "Define a status-code-backed Coalton error ADT (`derive Eq`, `define-type`,
   `*-from-status`, `*-message`, `HasErrorMessage`, and optional `->status`).
   Each entry is `(code Ctor)` (String payload), `(code Ctor :unit \"msg\")`
   (0-arg unit ctor), or `(nil Ctor)` (extra non-status String variant).
   `code` accepts literal integers or bound symbolic integer constants (e.g. `ffi:+mandrill-status-*+`)."
  (unless (and (symbolp name) (listp options) (consp entries))
    (error "def-status-error expects `(def-status-error Name (options...) (code Ctor) ...)`"))
  (multiple-value-bind (kebab ends-err) (%kebab-error-base name (getf options :prefix))
    (declare (ignore ends-err))
    (let* ((pkg         (or (symbol-package name) *package*))
           (from-fn     (getf options :from-status (symb-in pkg kebab "-FROM-STATUS")))
           (msg-fn      (getf options :message     (symb-in pkg kebab "-MESSAGE")))
           (to-st-opt   (getf options :to-status nil))
           (to-st-fn    (cond
                          ((not (opt-true-p to-st-opt)) nil)
                          ((%opt-explicit-true-p to-st-opt) (symb-in pkg kebab "->STATUS"))
                          (t to-st-opt)))
           (export-p    (getf options :export :auto))
           (unexp-ctor  (or (getf options :unexpected)
                            (error "def-status-error ~S requires :unexpected Ctor" name)))
           (parsed      (mapcar
                         (lambda (e)
                           (unless (and (consp e) (>= (length e) 2))
                             (error "def-status-error ~S entry must be `(code Ctor [:unit \"msg\"])`, got ~S" name e))
                           (let* ((raw-code (first e))
                                  (code (if (or (null raw-code) (eq raw-code 'coalton:Nil))
                                            nil
                                            (%eval-int-const raw-code (format nil "def-status-error ~A entry ~S" name e))))
                                  (ctor (second e))
                                  (rest (cddr e))
                                  (unit-msg nil)
                                  (is-unit nil))
                             (when rest
                               (unless (and (= (length rest) 2) (eq (first rest) :unit) (stringp (second rest)))
                                 (error "Unknown option in def-status-error ~S entry ~S" name e))
                               (setf is-unit t unit-msg (second rest)))
                             (list :code code :ctor ctor :unit is-unit :unit-msg unit-msg)))
                         entries))
           (status-entries (remove-if-not (lambda (p) (integerp (getf p :code))) parsed))
           (forms nil))
      (push '(coalton:derive coalton-prelude:Eq) forms)
      (push `(coalton:define-type ,name
               ,@(mapcar (lambda (p)
                           (if (getf p :unit)
                               (getf p :ctor)
                               `(,(getf p :ctor) coalton:String)))
                         parsed)
               (,unexp-ctor coalton:I32 coalton:String))
            forms)
      (push `(coalton:declare ,from-fn (coalton:I32 cl:* coalton:String coalton:-> ,name)) forms)
      (push `(coalton:define (,from-fn ,g!code ,g!ctx)
               (coalton:cond
                 ,@(mapcar (lambda (p)
                             `((coalton-prelude:== ,g!code ,(getf p :code))
                               ,(if (getf p :unit) (getf p :ctor) `(,(getf p :ctor) ,g!ctx))))
                           status-entries)
                 (coalton:True (,unexp-ctor ,g!code ,g!ctx))))
            forms)
      (push `(coalton:declare ,msg-fn (,name coalton:-> coalton:String)) forms)
      (push `(coalton:define (,msg-fn ,g!err)
               (coalton:match ,g!err
                 ,@(mapcar (lambda (p)
                             (if (getf p :unit)
                                 `((,(getf p :ctor)) ,(getf p :unit-msg))
                                 `((,(getf p :ctor) ,g!m) ,g!m)))
                           parsed)
                 ((,unexp-ctor coalton:_ ,g!m) ,g!m)))
            forms)
      (push `(coalton:define-instance (effect:HasErrorMessage ,name)
               (coalton:define (effect:error-message ,g!e) (,msg-fn ,g!e)))
            forms)
      (when to-st-fn
        (push `(coalton:declare ,to-st-fn (,name coalton:-> coalton:I32)) forms)
        (push `(coalton:define (,to-st-fn ,g!err)
                 (coalton:match ,g!err
                   ,@(mapcar (lambda (p)
                               (let ((c (if (integerp (getf p :code))
                                            (getf p :code)
                                            mandrill-ffi:+mandrill-status-internal-defect+)))
                                 (if (getf p :unit)
                                     `((,(getf p :ctor)) ,c)
                                     `((,(getf p :ctor) coalton:_) ,c))))
                             parsed)
                   ((,unexp-ctor ,g!c coalton:_) ,g!c)))
              forms))
      (%wrap-with-optional-export
       export-p (list* name from-fn msg-fn to-st-fn unexp-ctor (mapcar (lambda (p) (getf p :ctor)) parsed))
       `(coalton:coalton-toplevel ,@(nreverse forms))))))

;;; 7. Domain Record / View-Model / SQL Row / JSON Codec (`effect:def-record`)

(defmacro! effect:def-record (name-spec options &body field-specs)
  "Define a Coalton record struct (or `:sealed t` private-constructor ADT) with exported
   read accessors, `:derive (:eq :ord :sql :json)` shorthand, `:json :keyword-name` field keys,
   optional `:make` constructor wrapper, `:builder` keyword-spec macro, `:schema` auto-derived
   `def-schema`, SQL `RowDecoder` + `*sql-row-columns*` registration, and Rust `JsonWriter` `JsonEncode`."
  (let* ((is-param   (consp name-spec))
         (type-name  (if is-param (first name-spec) name-spec))
         (type-expr  name-spec))
    (unless (symbolp type-name)
      (error "def-record expects a struct name or `(Name :tvar ...)`, got ~S" name-spec))
    (let* ((pkg         (or (symbol-package type-name) *package*))
           (prefix      (getf options :prefix))
           (derive-list (let ((d (getf options :derive nil)))
                          (unless (listp d)
                            (error "def-record ~S :derive expects a list of keywords (:eq :ord :sql :json), got ~S" type-name d))
                          (dolist (k d d)
                            (unless (member k '(:eq :ord :sql :json) :test #'eq)
                              (error "def-record ~S :derive unknown keyword ~S (allowed: :eq :ord :sql :json)" type-name k)))))
           (eq-p        (or (opt-true-p (getf options :eq nil))
                            (not (null (member :eq derive-list :test #'eq)))))
           (ord-p       (or (opt-true-p (getf options :ord nil))
                            (not (null (member :ord derive-list :test #'eq)))))
           (sql-p       (or (opt-true-p (getf options :sql nil))
                            (not (null (member :sql derive-list :test #'eq)))))
           (json-p      (or (opt-true-p (getf options :json nil))
                            (not (null (member :json derive-list :test #'eq)))))
           (sealed-p    (opt-true-p (getf options :sealed nil)))
           (ctor-sym    (if sealed-p (symb-in pkg "%" type-name) type-name))
           (make-opt    (getf options :make nil))
           (make-fn     (cond
                          ((not (opt-true-p make-opt)) nil)
                          ((%opt-explicit-true-p make-opt)
                           (symb-in pkg "MAKE-" (or prefix (camel->kebab type-name))))
                          (t make-opt)))
           (builder-opt (getf options :builder nil))
           (builder-name (cond
                           ((not (opt-true-p builder-opt)) nil)
                           ((consp builder-opt)
                            (unless (= (length builder-opt) 2)
                              (error "def-record ~S :builder list form expects `(macro-name ctor-fn)`, got ~S" type-name builder-opt))
                            (first builder-opt))
                           ((symbolp builder-opt) builder-opt)
                           (t (error "def-record ~S :builder expects a macro symbol or `(macro-name ctor-fn)`, got ~S"
                                     type-name builder-opt))))
           (builder-target (cond
                             ((consp builder-opt) (second builder-opt))
                             (make-fn make-fn)
                             (t ctor-sym)))
           (schema-opt  (getf options :schema nil))
           (schema-name (when (opt-true-p schema-opt)
                          (if (%opt-explicit-true-p schema-opt)
                              (symb-in pkg (or prefix (camel->kebab type-name)) "-SCHEMA")
                              schema-opt)))
           (accessors-p (opt-true-p (getf options :accessors t)))
           (updaters-p  (opt-true-p (getf options :updaters nil)))
           (export-p    (getf options :export :auto))
           (fields      (mapcar (lambda (s) (%parse-record-field s pkg)) field-specs))
           (field-count (length fields))
           (derives     (append (when eq-p '(coalton-prelude:Eq))
                                (when ord-p '(coalton-prelude:Ord))))
           (exported    (list type-name make-fn builder-name schema-name))
           (sql-cols    (when sql-p
                          (loop for f in fields
                                for col-opt = (getf f :col)
                                collect (cond
                                          ((null col-opt) (kebab->snake (getf f :name)))
                                          ((stringp col-opt) col-opt)
                                          ((symbolp col-opt) (kebab->snake col-opt))
                                          (t (error "def-record ~S field ~S :col expects string or symbol, got ~S"
                                                    type-name (getf f :name) col-opt))))))
           (forms       nil)
           (top-forms   nil))
      (unless fields
        (error "def-record ~S requires at least one field" type-name))
      (when sql-p
        (register-sql-row-columns type-name sql-cols))
      (when derives
        (push `(coalton:derive ,@derives) forms))
      (if sealed-p
          (push `(coalton:define-type ,type-expr
                   (,ctor-sym ,@(mapcar (lambda (f) (getf f :type)) fields)))
                forms)
          (push `(coalton:define-struct ,type-expr
                   ,@(mapcar (lambda (f) `(,(getf f :name) ,(getf f :type))) fields))
                forms))
      ;; Optional exported constructor wrapper (`make-*`)
      (when make-fn
        (let ((pvars (loop for f in fields collect (gensym (symbol-name (getf f :name))))))
          (push `(coalton:declare ,make-fn
                                  ,(%build-coalton-fn-sig nil (mapcar (lambda (f) (getf f :type)) fields) type-expr pkg))
                forms)
          (push `(coalton:define (,make-fn ,@pvars) (,ctor-sym ,@pvars)) forms)))
      ;; Exported read accessors
      (when accessors-p
        (loop for f in fields
              for idx from 0 do
                (let* ((fname    (getf f :name))
                       (ftype    (getf f :type))
                       (custom   (getf f :accessor))
                       (acc-name (or custom
                                     (if prefix
                                         (symb-in pkg prefix "-" fname)
                                         (symb-in pkg (camel->kebab type-name) "-" fname)))))
                  (push acc-name exported)
                  (push `(coalton:declare ,acc-name (,type-expr coalton:-> ,ftype)) forms)
                  (if sealed-p
                      (let ((pat-vars (loop for j from 0 below field-count
                                            collect (if (= j idx) g!v 'coalton:_))))
                        (push `(coalton:define (,acc-name (,ctor-sym ,@pat-vars)) ,g!v) forms))
                      (let ((dot-acc (intern (concatenate 'string "." (symbol-name fname)) pkg)))
                        (push `(coalton:define (,acc-name ,g!rec) (,dot-acc ,g!rec)) forms))))))
      ;; Optional functional copy-updaters (`:updaters t`, `:with fn`, `:with-some fn`)
      (loop for f in fields
            for idx from 0 do
              (let* ((fname       (getf f :name))
                     (ftype       (getf f :type))
                     (with-fn     (or (getf f :with)
                                      (when updaters-p
                                        (if prefix
                                            (symb-in pkg prefix "-WITH-" fname)
                                            (symb-in pkg (camel->kebab type-name) "-WITH-" fname)))))
                     (with-some-fn (getf f :with-some)))
                (flet ((emit-updater (fn-sym arg-type replacement-fn)
                         (push fn-sym exported)
                         (push `(coalton:declare ,fn-sym
                                                 ,(%build-coalton-fn-sig nil (list type-expr arg-type) type-expr pkg))
                               forms)
                         (if sealed-p
                             (let* ((pvars (loop for other in fields
                                                 for j from 0
                                                 collect (if (= j idx)
                                                             'coalton:_
                                                             (gensym (symbol-name (getf other :name))))))
                                    (new-args (loop for pv in pvars
                                                    for j from 0
                                                    collect (if (= j idx) (funcall replacement-fn) pv))))
                               (push `(coalton:define (,fn-sym (,ctor-sym ,@pvars) ,g!val)
                                        (,ctor-sym ,@new-args))
                                     forms))
                             (let ((copy-args
                                     (loop for other in fields
                                           for oname = (getf other :name)
                                           for odot  = (intern (concatenate 'string "." (symbol-name oname)) pkg)
                                           collect (if (eq oname fname) (funcall replacement-fn) `(,odot ,g!rec)))))
                               (push `(coalton:define (,fn-sym ,g!rec ,g!val)
                                        (,ctor-sym ,@copy-args))
                                     forms)))))
                  (when with-fn
                    (emit-updater with-fn ftype (lambda () g!val)))
                  (when with-some-fn
                    (unless (%optional-type-p ftype)
                      (error "def-record ~S :with-some ~S requires an (Optional T) field type, got ~S"
                             type-name with-some-fn ftype))
                    (emit-updater with-some-fn (second ftype)
                                  (lambda () `(coalton-prelude:Some ,g!val)))))))
      ;; Optional SQL `RowDecoder`
      (when sql-p
        (let* ((row-dec-cls    (%require-pkg-sym "EFFECT-SQL" "ROWDECODER" "def-record :sql"))
               (decode-row-fn  (%require-pkg-sym "EFFECT-SQL" "DECODE-ROW" "def-record :sql"))
               (sql-row-get-fn (%require-pkg-sym "EFFECT-SQL" "SQL-ROW-GET" "def-record :sql"))
               (fvars          (loop for f in fields collect (gensym (symbol-name (getf f :name))))))
          (push `(coalton:define-instance (,row-dec-cls ,type-expr)
                   (coalton:define (,decode-row-fn ,g!row)
                     (coalton:do
                       ,@(loop for fv in fvars
                               for idx from 0
                               collect `(,fv coalton:<- (,sql-row-get-fn ,idx ,g!row)))
                       (coalton-prelude:Ok (,ctor-sym ,@fvars)))))
                forms)))
      ;; Optional Rust `JsonWriter` `JsonEncode` (via `effect:JsonFieldEncode`)
      (when json-p
        (if sealed-p
            (let* ((fvars (loop for f in fields
                                collect (if (%record-field-json-key type-name f)
                                            (gensym (symbol-name (getf f :name)))
                                            'coalton:_)))
                   (json-steps
                     (loop for f in fields
                           for fv in fvars
                           for jkey = (%record-field-json-key type-name f)
                           when jkey
                           collect `(effect:json-write-field ,g!w ,jkey ,fv))))
              (push `(coalton:define-instance (effect:JsonEncode ,type-expr)
                       (coalton:define (effect:json-write-into ,g!w (,ctor-sym ,@fvars))
                         (coalton:do
                           (effect:json-writer-begin-object ,g!w)
                           ,@json-steps
                           (effect:json-writer-end-object ,g!w))))
                    forms))
            (let ((json-steps
                    (loop for f in fields
                          for jkey = (%record-field-json-key type-name f)
                          when jkey
                          collect (let* ((fname   (getf f :name))
                                         (dot-acc (intern (concatenate 'string "." (symbol-name fname)) pkg)))
                                    `(effect:json-write-field ,g!w ,jkey (,dot-acc ,g!val))))))
              (push `(coalton:define-instance (effect:JsonEncode ,type-expr)
                       (coalton:define (effect:json-write-into ,g!w ,g!val)
                         (coalton:do
                           (effect:json-writer-begin-object ,g!w)
                           ,@json-steps
                           (effect:json-writer-end-object ,g!w))))
                    forms))))
      ;; Assemble top-level forms
      (when sql-p
        (push `(cl:eval-when (:compile-toplevel :load-toplevel :execute)
                 (effect-internal:register-sql-row-columns ',type-name ',sql-cols))
              top-forms))
      (push `(coalton:coalton-toplevel ,@(nreverse forms)) top-forms)
      ;; Optional Clojure/Malli keyword-spec constructor macro (`:builder`)
      (when builder-name
        (let ((descs (loop for f in fields
                           for fname = (getf f :name)
                           for ftype = (getf f :type)
                           for kw = (let ((arg (getf f :arg)))
                                      (cond
                                        ((keywordp arg) arg)
                                        (arg (intern (symbol-name arg) "KEYWORD"))
                                        (t (intern (symbol-name fname) "KEYWORD"))))
                           for has-def = (getf f :has-default)
                           for opt-p = (%optional-type-p ftype)
                           collect (list :kw kw
                                         :required (and (not has-def) (not opt-p))
                                         :has-default has-def
                                         :default (getf f :default)))))
          (push `(cl:defmacro ,builder-name (cl:&rest ,g!args)
                   (effect-internal:expand-record-builder
                    ',builder-name ',builder-target ',descs ,g!args))
                top-forms)))
      ;; Optional auto-derived Malli `def-schema` (`:schema`)
      (when schema-name
        (let* ((map-ctor (if sealed-p `(:sealed ,ctor-sym) type-name))
               (map-clauses
                 (loop for f in fields
                       for fname = (getf f :name)
                       for spec = (or (getf f :schema) (getf f :raw-spec))
                       for jkey = (or (%record-field-json-key type-name f) (kebab->snake fname))
                       collect (if (and (consp spec) (eq (first spec) :opt) (= (length spec) 2))
                                   `(,fname ,(second spec) :key ,jkey :optional cl:t)
                                   `(,fname ,spec :key ,jkey)))))
          (push `(effect:def-schema ,schema-name ,type-expr
                   (:map ,map-ctor ,@map-clauses)
                   :export cl:nil)
                top-forms)))
      (let ((body-form (if (= (length top-forms) 1)
                           (first top-forms)
                           `(cl:progn ,@(nreverse top-forms)))))
        (%wrap-with-optional-export export-p exported body-form)))))

;;; 8. Custom `Effect` Environment Macro (`effect:def-env`) -------------------

(defmacro! effect:def-env (name extra-fields &key prefix capabilities (ctor :auto) (export :auto))
  "Define a custom Coalton `Effect` environment struct holding `rt` + `cancel` + `extra-fields`,
   emitting its constructor and every requested `Has*` capability instance invisibly."
  (unless (symbolp name)
    (error "def-env expects a symbol environment name, got ~S" name))
  (let* ((pkg         (or (symbol-package name) *package*))
         (kebab       (if prefix (string-upcase (princ-to-string prefix)) (camel->kebab name)))
         (ctor-fn     (cond ((eq ctor :auto) (symb-in pkg "MAKE-" kebab))
                            ((%opt-explicit-true-p ctor) (symb-in pkg "MAKE-" kebab))
                            ((opt-true-p ctor) ctor)
                            (t nil)))
         (rt-sym      (symb-in pkg "RT"))
         (cancel-sym  (symb-in pkg "CANCEL"))
         (dot-rt      (intern ".RT" pkg))
         (dot-cancel  (intern ".CANCEL" pkg))
         (norm-extras (mapcar (lambda (f)
                                (list (normalize-field-name (first f) pkg)
                                      (resolve-type-spec (second f))))
                              extra-fields))
         (all-fields  (list* `(,rt-sym effect:RuntimeHandle)
                             `(,cancel-sym effect:CancellationToken)
                             norm-extras))
         (cap-list    (%expand-capabilities-list capabilities))
         (exported    (list name ctor-fn))
         (forms       nil))
    (push `(coalton:define-struct ,name ,@all-fields) forms)
    (when ctor-fn
      (let ((pvars (loop for f in all-fields collect (gensym (symbol-name (first f))))))
        (push `(coalton:declare ,ctor-fn
                                ,(%build-coalton-fn-sig nil (mapcar #'second all-fields) name pkg))
              forms)
        (push `(coalton:define (,ctor-fn ,@pvars) (,name ,@pvars)) forms)))
    (dolist (f norm-extras)
      (let* ((fname    (first f))
             (ftype    (second f))
             (acc-name (symb-in pkg kebab "-" fname))
             (dot-acc  (intern (concatenate 'string "." (symbol-name fname)) pkg)))
        (push acc-name exported)
        (push `(coalton:declare ,acc-name (,name coalton:-> ,ftype)) forms)
        (push `(coalton:define (,acc-name ,g!env) (,dot-acc ,g!env)) forms)))
    (dolist (cap cap-list)
      (multiple-value-bind (cls-sym method-sym slot-kind) (%capability-spec->class-and-method cap)
        (push `(coalton:define-instance (,cls-sym ,name)
                 (coalton:define (,method-sym ,g!env)
                   ,(if (eq slot-kind :rt) `(,dot-rt ,g!env) `(,dot-cancel ,g!env))))
              forms)))
    (%wrap-with-optional-export
     export exported
     `(coalton:coalton-toplevel ,@(nreverse forms)))))

(defmacro! effect:def-capability-instances (env-type &key (capabilities :all) (rt nil) (cancel nil))
  "Emit `Has*` capability instances for an existing Coalton environment struct `env-type`."
  (let* ((pkg        (or (symbol-package env-type) *package*))
         (dot-rt     (or rt (intern ".RT" pkg)))
         (dot-cancel (or cancel (intern ".CANCEL" pkg)))
         (cap-list   (%expand-capabilities-list capabilities))
         (forms      nil))
    (dolist (cap cap-list)
      (multiple-value-bind (cls-sym method-sym slot-kind) (%capability-spec->class-and-method cap)
        (push `(coalton:define-instance (,cls-sym ,env-type)
                 (coalton:define (,method-sym ,g!env)
                   ,(if (eq slot-kind :rt) `(,dot-rt ,g!env) `(,dot-cancel ,g!env))))
              forms)))
    `(coalton:coalton-toplevel ,@(nreverse forms))))

;;; 9. Contracting FFI Effect Wrapper Macro (`effect:def-ffi-effect`) ---------

(defmacro! effect:def-ffi-effect (name sig &key sync cap handle from-handle async
                                                not-found-none on-event ev-var op-id-var
                                                err err-fn ctx status rt-var
                                                let-binds validate lisp (export :auto))
  "Contract repetitive FFI wrapper definitions inside `cl/effect*` libraries.
   Supports:
   - `:sync t` for runtime-less `eff-sync` wrappers,
   - `:cap ... :handle ...` for capability-gated `eff:from-ffi-rt` wrappers,
   - `:from-handle (var accessor)` extracting `rt-raw` from a handle parameter,
   - `:async t` submitting via `effect:await-runtime-op`,
   - `:not-found-none t` converting `StatusNotFound` into `(Ok None)`,
   - `:export :auto` (default) honoring package auto-export settings."
  (unless (symbolp name)
    (error "def-ffi-effect expects a symbol name, got ~S" name))
  (let ((arrow-pos (position-if (lambda (x) (and (symbolp x) (string= (symbol-name x) "->"))) sig)))
    (unless (and arrow-pos (= (+ arrow-pos 2) (length sig)))
      (error "def-ffi-effect ~S expects `((arg Type) ... -> RetType)`, got ~S" name sig))
    (let* ((pkg           (or (symbol-package name) *package*))
           (rt-sym        (or rt-var (symb-in pkg "RT-RAW")))
           (param-specs   (subseq sig 0 arrow-pos))
           (ret-type      (resolve-type-spec (nth (1+ arrow-pos) sig)))
           (param-names   (mapcar #'first param-specs))
           (param-types   (mapcar (lambda (p) (resolve-type-spec (second p))) param-specs))
           (let-vars      (mapcar #'first let-binds))
           (lisp-atoms    (flatten-tree lisp))
           (not-found-p   (opt-true-p not-found-none))
           (async-p       (opt-true-p async))
           (status-p      (opt-true-p status))
           (inner-ret     (if (and not-found-p (%optional-type-p ret-type))
                              (second ret-type)
                              ret-type))
           (eff-ret-val   (if (and not-found-p (not (%optional-type-p ret-type)))
                              `(coalton-prelude:Optional ,ret-type)
                              ret-type)))
      (flet ((used-in-lisp (candidates)
               (remove-duplicates
                (remove-if-not (lambda (v) (member v lisp-atoms :test #'eq)) candidates))))
        (let ((form
                (cond
                  ((opt-true-p sync)
                   (let* ((err-ty     (or err :e))
                          (eff-ret    `(effect:Effect :r ,err-ty ,ret-type))
                          (full-sig   (%build-coalton-fn-sig nil param-types eff-ret pkg))
                          (capture    (used-in-lisp (append param-names let-vars)))
                          (inner      `(effect:eff-sync
                                        (coalton:fn ()
                                          (coalton:lisp (coalton:-> ,ret-type) ,capture ,lisp))))
                          (body-form  (if let-binds `(coalton:let ,let-binds ,inner) inner)))
                     `(coalton:coalton-toplevel
                        (coalton:declare ,name ,full-sig)
                        (coalton:define (,name ,@param-names) ,body-form))))
                  (t
                   (when from-handle
                     (unless (and (consp from-handle) (= (length from-handle) 2)
                                  (symbolp (first from-handle)) (symbolp (second from-handle)))
                       (error "def-ffi-effect ~S :from-handle expects `(var accessor)`, got ~S" name from-handle)))
                   (unless (and (or from-handle (and cap handle)) err err-fn ctx lisp)
                     (error "def-ffi-effect ~S requires (:cap & :handle) or :from-handle, plus :err, :err-fn, :ctx, and :lisp" name))
                   (let* ((constraints (when cap `((,cap :r))))
                          (eff-ret     `(effect:Effect :r ,err ,eff-ret-val))
                          (full-sig    (%build-coalton-fn-sig constraints param-types eff-ret pkg))
                          (ask-steps   (unless from-handle
                                         (list `(,g!rth coalton:<- (effect:eff-asks ,handle)))))
                          (rt-bind     (if from-handle
                                           `(,rt-sym (effect:runtime-handle-raw (,(second from-handle) ,(first from-handle))))
                                           `(,rt-sym (effect:runtime-handle-raw ,g!rth))))
                          (core-expr
                            (if async-p
                                (let* ((op-id-sym (or op-id-var (symb-in pkg "OP-ID")))
                                       (ev-sym    (if on-event (or ev-var (symb-in pkg "EV")) g!ev))
                                       (capture   (used-in-lisp (list* rt-sym op-id-sym (append param-names let-vars))))
                                       (ok-expr   (cond
                                                    (on-event
                                                     (if not-found-p `(effect:eff-map coalton-prelude:Some ,on-event) on-event))
                                                    ((or status-p (eq inner-ret 'coalton:Unit))
                                                     (if not-found-p
                                                         '(effect:eff-succeed (coalton-prelude:Some coalton:Unit))
                                                         '(effect:eff-unit)))
                                                    (t
                                                     (if not-found-p
                                                         `(effect:eff-succeed (coalton-prelude:Some ,ev-sym))
                                                         `(effect:eff-succeed ,ev-sym)))))
                                       (err-expr  `(effect:eff-fail
                                                    (,err-fn ,g!st (effect:runtime-last-error-detail ,rt-sym ,g!st ,ctx)))))
                                  `(coalton:do
                                     (,ev-sym coalton:<-
                                       (effect:await-runtime-op
                                        (coalton:fn (coalton:_ ,op-id-sym)
                                          (coalton:lisp (coalton:-> coalton:I32) ,capture ,lisp))))
                                     (coalton:let ((,g!st (effect:async-event-status ,ev-sym)))
                                       (coalton:if (coalton-prelude:== ,g!st 0)
                                                   ,ok-expr
                                                   ,(if not-found-p
                                                        `(coalton:if (coalton-prelude:== ,g!st ,mandrill-ffi:+mandrill-status-not-found+)
                                                                     (effect:eff-succeed coalton-prelude:None)
                                                                     ,err-expr)
                                                        err-expr)))))
                                (let* ((capture     (used-in-lisp (cons rt-sym (append param-names let-vars))))
                                       (wrapped-ffi (if status-p `(ffi-status ,lisp) `(ffi-result ,lisp)))
                                       (helper-fn   (if not-found-p 'effect:from-ffi-rt-opt 'effect:from-ffi-rt)))
                                  `(,helper-fn ,err-fn ,rt-sym ,ctx
                                     (coalton:fn ()
                                       (coalton:lisp (coalton:-> (coalton-prelude:Result coalton:I32 ,inner-ret))
                                                     ,capture
                                         ,wrapped-ffi))))))
                          (bound-expr  `(coalton:let* (,rt-bind ,@let-binds)
                                          ,core-expr))
                          (do-steps    (append validate ask-steps (list bound-expr))))
                     `(coalton:coalton-toplevel
                        (coalton:declare ,name ,full-sig)
                        (coalton:define (,name ,@param-names)
                          ,(if (= (length do-steps) 1)
                               (first do-steps)
                               `(coalton:do ,@do-steps)))))))))
          (%wrap-with-optional-export export (list name) form))))))

;;; 10. Malli-Style Data-Driven Keyword Schemas (`schema-spec`, `def-schema`) -

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %infer-schema-type (spec)
    "Infer the Coalton result type of a Malli-style keyword schema spec."
    (cond
      ((eq spec :string) 'coalton:String)
      ((eq spec :uuid)   'coalton:String)
      ((eq spec :slug)   'coalton:String)
      ((eq spec :i64)    'coalton:I64)
      ((eq spec :u64)    'coalton:U64)
      ((eq spec :f64)    'coalton:F64)
      ((eq spec :bool)   'coalton:Boolean)
      ((consp spec)
       (case (first spec)
         (:string 'coalton:String)
         (:uuid   'coalton:String)
         (:slug   'coalton:String)
         (:i64    'coalton:I64)
         (:u64    'coalton:U64)
         (:f64    'coalton:F64)
         (:bool   'coalton:Boolean)
         (:enum   'coalton:String)
         (:opt    `(coalton-prelude:Optional ,(%infer-schema-type (second spec))))
         (:list   `(coalton:List ,(%infer-schema-type (second spec))))
         (:map    (if (and (consp (second spec)) (eq (first (second spec)) :sealed))
                      nil
                      (second spec)))
         (:refine (%infer-schema-type (fourth spec)))
         (otherwise nil)))
      (t nil)))

  (defun %wrap-schema-error (expr err-msg)
    (if err-msg
        `(effect:schema-with-error ,err-msg ,expr)
        expr))

  (defun %compile-schema-string-spec (opts)
    (unless (evenp (length opts))
      (error "schema-spec (:string ...) options must be a keyword plist, got ~S" opts))
    (let ((trim-p nil) (downcase-p nil) (non-empty-p nil)
          (min-len nil) (max-len nil) (err-msg nil))
      (loop for (k v) on opts by #'cddr do
        (case k
          (:trim      (setf trim-p (opt-true-p v)))
          (:downcase  (setf downcase-p (opt-true-p v)))
          (:non-empty (setf non-empty-p (opt-true-p v)))
          (:min       (setf min-len v))
          (:max       (setf max-len v))
          (:error     (setf err-msg v))
          (otherwise (error "Unknown :string schema option ~S (supported: :trim :downcase :non-empty :min :max :error)" k))))
      (let ((expr '(effect:schema-string)))
        (when trim-p      (setf expr `(effect:schema-trimmed ,expr)))
        (when downcase-p  (setf expr `(effect:schema-downcased ,expr)))
        (when non-empty-p (setf expr `(effect:schema-refine effect:non-empty? "string must not be empty" ,expr)))
        (when min-len     (setf expr `(effect:schema-min-length ,min-len ,expr)))
        (when max-len     (setf expr `(effect:schema-max-length ,max-len ,expr)))
        (%wrap-schema-error expr err-msg))))

  (defun %compile-schema-uuid-spec (opts)
    (unless (evenp (length opts))
      (error "schema-spec (:uuid ...) options must be a keyword plist, got ~S" opts))
    (let ((trim-p t) (downcase-p nil) (err-msg nil))
      (loop for (k v) on opts by #'cddr do
        (case k
          (:trim     (setf trim-p (opt-true-p v)))
          (:downcase (setf downcase-p (opt-true-p v)))
          (:error    (setf err-msg v))
          (otherwise (error "Unknown :uuid schema option ~S (supported: :trim :downcase :error)" k))))
      (let ((expr '(effect:schema-string)))
        (when trim-p     (setf expr `(effect:schema-trimmed ,expr)))
        (when downcase-p (setf expr `(effect:schema-downcased ,expr)))
        (setf expr `(effect:schema-refine effect:valid-uuid? "expected valid RFC-4122 UUID" ,expr))
        (%wrap-schema-error expr err-msg))))

  (defun %compile-schema-slug-spec (opts)
    (unless (evenp (length opts))
      (error "schema-spec (:slug ...) options must be a keyword plist, got ~S" opts))
    (let ((trim-p nil) (downcase-p nil) (min-len nil) (max-len nil) (err-msg nil))
      (loop for (k v) on opts by #'cddr do
        (case k
          (:trim     (setf trim-p (opt-true-p v)))
          (:downcase (setf downcase-p (opt-true-p v)))
          (:min      (setf min-len v))
          (:max      (setf max-len v))
          (:error    (setf err-msg v))
          (otherwise (error "Unknown :slug schema option ~S (supported: :trim :downcase :min :max :error)" k))))
      (let ((expr '(effect:schema-string)))
        (when trim-p     (setf expr `(effect:schema-trimmed ,expr)))
        (when downcase-p (setf expr `(effect:schema-downcased ,expr)))
        (setf expr `(effect:schema-refine effect:valid-slug? "expected lowercase ASCII slug (a-z, 0-9, -, _)" ,expr))
        (when min-len    (setf expr `(effect:schema-min-length ,min-len ,expr)))
        (when max-len    (setf expr `(effect:schema-max-length ,max-len ,expr)))
        (%wrap-schema-error expr err-msg))))

  (defun %compile-schema-int-spec (opts)
    (unless (evenp (length opts))
      (error "schema-spec (:i64 ...) options must be a keyword plist, got ~S" opts))
    (let ((lo nil) (hi nil) (has-lo nil) (has-hi nil) (err-msg nil))
      (loop for (k v) on opts by #'cddr do
        (case k
          (:min   (setf lo v has-lo t))
          (:max   (setf hi v has-hi t))
          (:error (setf err-msg v))
          (otherwise (error "Unknown :i64 schema option ~S (supported: :min :max :error)" k))))
      (let ((expr
              (cond
                ((and has-lo has-hi) `(effect:schema-int-range ,lo ,hi))
                (has-lo
                 (let ((n (gensym "N")))
                   `(effect:schema-refine
                     (coalton:fn (,n) (coalton-prelude:>= ,n ,lo))
                     (effect:cat "integer must be >= " (effect:i64->string ,lo))
                     (effect:schema-i64))))
                (has-hi
                 (let ((n (gensym "N")))
                   `(effect:schema-refine
                     (coalton:fn (,n) (coalton-prelude:<= ,n ,hi))
                     (effect:cat "integer must be <= " (effect:i64->string ,hi))
                     (effect:schema-i64))))
                (t '(effect:schema-i64)))))
        (%wrap-schema-error expr err-msg))))

  (defun %compile-schema-u64-spec (opts)
    (unless (evenp (length opts))
      (error "schema-spec (:u64 ...) options must be a keyword plist, got ~S" opts))
    (let ((lo nil) (hi nil) (has-lo nil) (has-hi nil) (err-msg nil))
      (loop for (k v) on opts by #'cddr do
        (case k
          (:min   (setf lo v has-lo t))
          (:max   (setf hi v has-hi t))
          (:error (setf err-msg v))
          (otherwise (error "Unknown :u64 schema option ~S (supported: :min :max :error)" k))))
      (let ((expr
              (cond
                ((and has-lo has-hi) `(effect:schema-u64-range ,lo ,hi))
                (has-lo
                 (let ((n (gensym "N")))
                   `(effect:schema-refine
                     (coalton:fn (,n) (coalton-prelude:>= ,n ,lo))
                     (effect:cat "unsigned integer must be >= " (effect:u64->string ,lo))
                     (effect:schema-u64))))
                (has-hi
                 (let ((n (gensym "N")))
                   `(effect:schema-refine
                     (coalton:fn (,n) (coalton-prelude:<= ,n ,hi))
                     (effect:cat "unsigned integer must be <= " (effect:u64->string ,hi))
                     (effect:schema-u64))))
                (t '(effect:schema-u64)))))
        (%wrap-schema-error expr err-msg))))

  (defun %compile-schema-f64-spec (opts)
    (unless (evenp (length opts))
      (error "schema-spec (:f64 ...) options must be a keyword plist, got ~S" opts))
    (let ((lo nil) (hi nil) (has-lo nil) (has-hi nil) (err-msg nil))
      (loop for (k v) on opts by #'cddr do
        (case k
          (:min   (setf lo v has-lo t))
          (:max   (setf hi v has-hi t))
          (:error (setf err-msg v))
          (otherwise (error "Unknown :f64 schema option ~S (supported: :min :max :error)" k))))
      (let ((expr
              (cond
                ((and has-lo has-hi) `(effect:schema-f64-range ,lo ,hi))
                (has-lo
                 (let ((n (gensym "X")))
                   `(effect:schema-refine
                     (coalton:fn (,n) (coalton-prelude:>= ,n ,lo))
                     (effect:cat "number must be >= " (effect:f64->string ,lo))
                     (effect:schema-f64))))
                (has-hi
                 (let ((n (gensym "X")))
                   `(effect:schema-refine
                     (coalton:fn (,n) (coalton-prelude:<= ,n ,hi))
                     (effect:cat "number must be <= " (effect:f64->string ,hi))
                     (effect:schema-f64))))
                (t '(effect:schema-f64)))))
        (%wrap-schema-error expr err-msg))))

  (defun %compile-schema-bool-spec (opts)
    (unless (evenp (length opts))
      (error "schema-spec (:bool ...) options must be a keyword plist, got ~S" opts))
    (let ((err-msg nil))
      (loop for (k v) on opts by #'cddr do
        (case k
          (:error (setf err-msg v))
          (otherwise (error "Unknown :bool schema option ~S (supported: :error)" k))))
      (%wrap-schema-error '(effect:schema-bool) err-msg)))

  (defun %compile-schema-enum-spec (args)
    (let ((allowed nil) (err-msg nil) (tail args))
      (loop while (and tail (stringp (first tail))) do
        (push (pop tail) allowed))
      (setf allowed (nreverse allowed))
      (unless allowed
        (error "schema-spec (:enum ...) requires one or more string literals, got ~S" args))
      (when tail
        (unless (and (= (length tail) 2) (eq (first tail) :error))
          (error "schema-spec (:enum ...) unexpected trailing options ~S" tail))
        (setf err-msg (second tail)))
      (let* ((s (gensym "ENUM"))
             (checks (mapcar (lambda (lit) `(coalton-prelude:== ,s ,lit)) allowed))
             (pred   (if (null (cdr checks)) (car checks) `(coalton:or ,@checks)))
             (msg    (format nil "expected one of: ~{~A~^, ~}" allowed)))
        (%wrap-schema-error
         `(effect:schema-refine (coalton:fn (,s) ,pred) ,msg (effect:schema-string))
         err-msg))))

  (defun %subspec-plist-get (subspec key)
    "Read keyword option KEY from a parameterized scalar schema spec like `(:string :trim t)`."
    (when (and (consp subspec)
               (member (first subspec) '(:string :uuid :slug :i64 :u64 :f64 :bool) :test #'eq)
               (evenp (length (rest subspec))))
      (getf (rest subspec) key)))

  (defun %split-scalar-map-opts (subspec)
    "Lift map-level options (`:default`, `:optional`, `:nullable`, `:key`) out of a parameterized
     scalar subspec like `(:string :trim t :default \"\")`, returning
     `(values clean-subspec opt-p has-default default-val wire-override)`."
    (if (and (consp subspec)
             (member (first subspec) '(:string :uuid :slug :i64 :u64 :f64 :bool) :test #'eq)
             (evenp (length (rest subspec))))
        (let ((clean nil) (opt-p nil) (has-default nil) (default-val nil) (wire-override nil))
          (loop for (k v) on (rest subspec) by #'cddr do
            (case k
              (:optional (setf opt-p (opt-true-p v)))
              (:nullable (setf opt-p (opt-true-p v)))
              (:default  (setf has-default t default-val v))
              (:key      (setf wire-override v))
              (otherwise (push k clean) (push v clean))))
          (let ((clean-opts (nreverse clean)))
            (values (if clean-opts (cons (first subspec) clean-opts) (first subspec))
                    opt-p has-default default-val wire-override)))
        (values subspec nil nil nil nil)))

  (defun %infer-schema-field-type (fc)
    "Infer the Coalton record field type spec for a `:map` field clause `(:name spec ...)`."
    (let* ((subspec (second fc))
           (opts    (cddr fc))
           (opt-p   (or (opt-true-p (getf opts :optional nil))
                        (opt-true-p (getf opts :nullable nil))))
           (has-def (not (null (member :default opts :test #'eq)))))
      (multiple-value-bind (clean-sub sub-opt sub-def _def-val _wire)
          (%split-scalar-map-opts subspec)
        (declare (ignore _def-val _wire))
        (when sub-opt (setf opt-p t))
        (when sub-def (setf has-def t))
        (labels ((base-type (s)
                   (cond
                     ((member s '(:string :uuid :slug) :test #'eq) :string)
                     ((eq s :i64) :i64)
                     ((eq s :u64) :u64)
                     ((eq s :f64) :f64)
                     ((eq s :bool) :bool)
                     ((consp s)
                      (case (first s)
                        (:string :string)
                        (:uuid   :string)
                        (:slug   :string)
                        (:enum   :string)
                        (:i64    :i64)
                        (:u64    :u64)
                        (:f64    :f64)
                        (:bool   :bool)
                        (:opt    (list :opt (base-type (second s))))
                        (:list   (list :list (base-type (second s))))
                        (otherwise (error "def-schema cannot infer record field type from ~S" s))))
                     (t (error "def-schema cannot infer record field type from ~S" s)))))
          (let ((bt (base-type clean-sub)))
            (if (and opt-p (not has-def)
                     (not (and (consp bt) (eq (first bt) :opt))))
                (list :opt bt)
                bt))))))

  (defun %compile-schema-map-spec (ctor-spec field-clauses)
    (let* ((sealed-p (and (consp ctor-spec) (eq (first ctor-spec) :sealed) (= (length ctor-spec) 2)))
           (ctor     (if sealed-p (second ctor-spec) ctor-spec)))
      (unless (and (symbolp ctor) (not (keywordp ctor)) field-clauses)
        (error "schema-spec (:map Ctor (:field spec) ...) requires a constructor symbol and >= 1 field, got ~S ~S"
               ctor-spec field-clauses))
      (let* ((pkg (or (symbol-package ctor) *package*))
             (jv  (gensym "JV"))
             (val (gensym "VAL"))
             (parsed
               (mapcar
                (lambda (fc)
                  (unless (and (consp fc) (>= (length fc) 2) (symbolp (first fc)))
                    (error "schema-spec :map field must be `(:name spec [:key \"k\"] [:optional t] [:default expr] [:error msg])`, got ~S" fc))
                  (let* ((fname       (normalize-field-name (first fc) pkg))
                         (subspec     (second fc))
                         (opts        (cddr fc))
                         (wire        (kebab->snake fname))
                         (opt-p       nil)
                         (has-default nil)
                         (default-val nil)
                         (field-err   nil)
                         (trim-p      nil)
                         (inline-opts nil))
                    (unless (evenp (length opts))
                      (error "schema-spec :map field ~S options must be a keyword plist, got ~S" fname opts))
                    (multiple-value-bind (clean-sub sub-opt sub-def sub-def-val sub-wire)
                        (%split-scalar-map-opts subspec)
                      (setf subspec clean-sub)
                      (when sub-opt (setf opt-p t))
                      (when sub-def (setf has-default t default-val sub-def-val))
                      (when sub-wire (setf wire sub-wire)))
                    (loop for (k v) on opts by #'cddr do
                      (case k
                        (:key       (setf wire v))
                        (:optional  (setf opt-p (opt-true-p v)))
                        (:nullable  (setf opt-p (opt-true-p v)))
                        (:default   (setf has-default t default-val v))
                        (:error     (setf field-err v))
                        (:trim      (when (opt-true-p v) (setf trim-p t))
                                    (push k inline-opts) (push v inline-opts))
                        (:downcase  (push k inline-opts) (push v inline-opts))
                        (:non-empty (push k inline-opts) (push v inline-opts))
                        (:min       (push k inline-opts) (push v inline-opts))
                        (:max       (push k inline-opts) (push v inline-opts))
                        (otherwise  (error "Unknown :map field option ~S on ~S" k fname))))
                    (when inline-opts
                      (unless (member subspec '(:string :uuid :slug :i64 :u64 :f64 :bool) :test #'eq)
                        (error "schema-spec :map field ~S cannot apply inline scalar options ~S to compound spec ~S"
                               fname (nreverse inline-opts) subspec))
                      (setf subspec (cons subspec (nreverse inline-opts))))
                    ;; Unwrap `(:opt inner)` on map fields so absent AND null both yield `Ok None`
                    (when (and (consp subspec) (eq (first subspec) :opt) (= (length subspec) 2)
                               (not opt-p) (not has-default))
                      (setf opt-p t
                            subspec (second subspec)))
                    (when (opt-true-p (%subspec-plist-get subspec :trim))
                      (setf trim-p t))
                    (unless field-err
                      (setf field-err (%subspec-plist-get subspec :error)))
                    (let* ((head-kw (if (consp subspec) (first subspec) subspec))
                           (blank-as-empty?
                             (or trim-p
                                 (not (null (member head-kw '(:uuid :slug :i64 :u64 :f64 :bool) :test #'eq))))))
                      (list :fname fname
                            :fvar  (gensym (symbol-name fname))
                            :evar  (gensym (symbol-name fname))
                            :wire  wire
                            :opt   (and opt-p (not has-default))
                            :has-default has-default
                            :default default-val
                            :blank-as-empty blank-as-empty?
                            :err   field-err
                            :dot   (intern (concatenate 'string "." (symbol-name fname)) pkg)
                            :sch   (%compile-schema-spec subspec pkg)))))
                field-clauses))
             (decode-steps
               (mapcar (lambda (f)
                         (let ((err-opt (if (getf f :err)
                                            `(coalton-prelude:Some ,(getf f :err))
                                            'coalton-prelude:None)))
                           (cond
                             ((getf f :has-default)
                              `(effect:json-object-default-field
                                ,(getf f :wire)
                                ,(getf f :sch)
                                ,(getf f :default)
                                ,(if (getf f :blank-as-empty) 'coalton:True 'coalton:False)
                                ,err-opt
                                ,jv))
                             ((getf f :opt)
                              `(effect:json-object-optional-field-with-error
                                ,(getf f :wire) ,(getf f :sch) ,err-opt ,jv))
                             (t
                              `(effect:json-object-field-with-error
                                ,(getf f :wire) ,(getf f :sch) ,err-opt ,jv)))))
                       parsed))
             (curried-ctor
               (reduce (lambda (f body) `(coalton:fn (,(getf f :fvar)) ,body))
                       parsed
                       :from-end t
                       :initial-value `(,ctor ,@(mapcar (lambda (f) (getf f :fvar)) parsed))))
             (accum-decode
               (reduce (lambda (acc step) `(effect:schema-ap ,acc ,step))
                       decode-steps
                       :initial-value `(coalton-prelude:Ok ,curried-ctor)))
             (encode-pairs
               (mapcar (lambda (f)
                         (let ((acc (if sealed-p (getf f :evar) `(,(getf f :dot) ,val))))
                           (if (getf f :opt)
                               (let ((x (gensym "OPT")))
                                 `(coalton-prelude:Tuple
                                   ,(getf f :wire)
                                   (coalton:match ,acc
                                     ((coalton-prelude:None) effect:JsonNull)
                                     ((coalton-prelude:Some ,x) (effect:schema-encode ,(getf f :sch) ,x)))))
                               `(coalton-prelude:Tuple
                                 ,(getf f :wire)
                                 (effect:schema-encode ,(getf f :sch) ,acc)))))
                       parsed))
             (encode-param (if sealed-p
                               `(,ctor ,@(mapcar (lambda (f) (getf f :evar)) parsed))
                               val)))
        `(effect:Schema
          (coalton:fn (,jv)
            (coalton:match ,jv
              ((effect:JsonObject coalton:_)
               ,accum-decode)
              (coalton:_
               (coalton-prelude:Err (effect:schema-error-single coalton:Nil "expected JSON object")))))
          (coalton:fn (,encode-param)
            (effect:JsonObject (coalton:make-list ,@encode-pairs)))))))

  (defun %compile-schema-spec (spec pkg)
    (cond
      ((eq spec :string) '(effect:schema-string))
      ((eq spec :uuid)   '(effect:schema-uuid))
      ((eq spec :slug)   '(effect:schema-slug))
      ((eq spec :i64)    '(effect:schema-i64))
      ((eq spec :u64)    '(effect:schema-u64))
      ((eq spec :f64)    '(effect:schema-f64))
      ((eq spec :bool)   '(effect:schema-bool))
      ((consp spec)
       (case (first spec)
         (:string    (%compile-schema-string-spec (rest spec)))
         (:uuid      (%compile-schema-uuid-spec (rest spec)))
         (:slug      (%compile-schema-slug-spec (rest spec)))
         (:i64       (%compile-schema-int-spec (rest spec)))
         (:u64       (%compile-schema-u64-spec (rest spec)))
         (:f64       (%compile-schema-f64-spec (rest spec)))
         (:bool      (%compile-schema-bool-spec (rest spec)))
         (:enum      (%compile-schema-enum-spec (rest spec)))
         (:opt
          (unless (= (length spec) 2)
            (error "schema-spec (:opt inner) expects 1 argument, got ~S" spec))
          `(effect:schema-optional ,(%compile-schema-spec (second spec) pkg)))
         (:list
          (unless (= (length spec) 2)
            (error "schema-spec (:list inner) expects 1 argument, got ~S" spec))
          `(effect:schema-list ,(%compile-schema-spec (second spec) pkg)))
         (:ref
          (unless (= (length spec) 2)
            (error "schema-spec (:ref schema-fn) expects 1 argument, got ~S" spec))
          `(,(second spec)))
         (:refine
          (unless (= (length spec) 4)
            (error "schema-spec (:refine pred msg inner) expects 3 arguments, got ~S" spec))
          `(effect:schema-refine ,(second spec) ,(third spec) ,(%compile-schema-spec (fourth spec) pkg)))
         (:transform
          (unless (= (length spec) 4)
            (error "schema-spec (:transform decode-fn encode-fn inner) expects 3 arguments, got ~S" spec))
          `(effect:schema-transform ,(second spec) ,(third spec) ,(%compile-schema-spec (fourth spec) pkg)))
         (:map
          (%compile-schema-map-spec (second spec) (cddr spec)))
         (otherwise
          (error "Unknown Malli-style schema-spec form ~S" spec))))
      (t (error "Invalid schema-spec ~S (expected keyword or (:map/:enum/:string/:uuid/:slug/:i64/:u64/:f64/:bool/:list/:opt/:ref ...))" spec)))))

(defmacro! effect:schema-spec (spec)
  "Compile a Clojure/Malli-style data-driven keyword specification into a typed Coalton `(Schema :a)`."
  (%compile-schema-spec spec *package*))

(defmacro! effect:def-schema (name &body args)
  "Define a named bidirectional Coalton `(Schema T)` from a Clojure/Malli-style keyword spec:
     (def-schema address-schema
       (:map Address
         (:street  (:string :trim cl:t :non-empty cl:t))
         (:country (:enum \"FI\" \"UA\"))))
   Optionally accepts an explicit result type and/or `:export cl:t`."
  (unless (and (symbolp name) (not (keywordp name)))
    (error "def-schema expects a non-keyword symbol name, got ~S" name))
  (let ((rest args) (export-p :auto))
    (loop while (and (>= (length rest) 2) (eq (first rest) :export)) do
      (setf export-p (second rest) rest (cddr rest)))
    (when (and (>= (length rest) 2)
               (eq (nth (- (length rest) 2) rest) :export))
      (setf export-p (car (last rest))
            rest (subseq rest 0 (- (length rest) 2))))
    (unless (or (= (length rest) 1) (= (length rest) 2))
      (error "def-schema ~S expects `(def-schema name [Type] spec [:export cl:t])`, got ~S" name args))
    (let* ((pkg      (or (symbol-package name) *package*))
           (has-type (= (length rest) 2))
           (spec     (if has-type (second rest) (first rest)))
           (self-record-p
             (and (not has-type)
                  (consp spec)
                  (eq (first spec) :map)
                  (consp (second spec))
                  (not (eq (first (second spec)) :sealed)))))
      (if self-record-p
          (let* ((field-clauses (rest spec))
                 (schema-sym    (symb-in pkg name "-SCHEMA"))
                 (record-fields (mapcar (lambda (fc)
                                          (list (first fc) (%infer-schema-field-type fc)))
                                        field-clauses))
                 (compiled      (%compile-schema-map-spec name field-clauses)))
            (%wrap-with-optional-export
             export-p (list name schema-sym)
             `(progn
                (effect:def-record ,name (:accessors cl:nil :export cl:nil)
                  ,@record-fields)
                (coalton:coalton-toplevel
                  (coalton:declare ,schema-sym (effect:Schema ,name))
                  (coalton:define ,schema-sym ,compiled)))))
          (let* ((ret-type (if has-type
                               (resolve-type-spec (first rest))
                               (or (%infer-schema-type spec)
                                   (error "def-schema ~S cannot infer Coalton type from ~S; pass explicit type `(def-schema ~S MyType ~S)`"
                                          name spec name spec))))
                 (void-sym (intern "VOID" pkg))
                 (compiled (%compile-schema-spec spec pkg)))
            (%wrap-with-optional-export
             export-p (list name)
             `(coalton:coalton-toplevel
                (coalton:declare ,name (,void-sym coalton:-> (effect:Schema ,ret-type)))
                (coalton:define (,name) ,compiled))))))))

;;; 11. Data-Driven Retry/Repeat Schedule Spec (`effect:schedule-spec`) -------

(defmacro! effect:schedule-spec (&rest opts)
  "Compile a Clojure/Malli-style data-driven schedule specification into a Coalton `Schedule`:
     (eff:schedule-spec :exponential (eff:duration-millis 50) :factor 2
                        :max (eff:duration-seconds 5) :recurs 4 :jitter cl:t)
     (eff:schedule-spec :spaced (eff:duration-millis 20) :recurs 3)
     (eff:schedule-spec :once)"
  (when (null opts)
    (error "schedule-spec requires at least one policy option (:once, :forever, :recurs, :spaced, or :exponential)"))
  (cond
    ((equal opts '(:once))    '(effect::%schedule-once))
    ((equal opts '(:forever)) '(effect::%schedule-forever))
    (t
     (unless (evenp (length opts))
       (error "schedule-spec expects a keyword plist (or bare :once / :forever), got ~S" opts))
     (let ((once-p nil) (forever-p nil) (recurs nil) (spaced nil)
           (exp-base nil) (factor nil) (max-dur nil) (while-pred nil) (jitter-p nil))
       (loop for (k v) on opts by #'cddr do
         (case k
           (:once        (setf once-p (opt-true-p v)))
           (:forever     (setf forever-p (opt-true-p v)))
           (:recurs      (setf recurs v))
           (:spaced      (setf spaced v))
           (:exponential (setf exp-base v))
           (:factor      (setf factor v))
           (:max         (setf max-dur v))
           (:while       (setf while-pred v))
           (:jitter      (setf jitter-p (opt-true-p v)))
           (otherwise    (error "Unknown schedule-spec option ~S" k))))
       (when (and exp-base (null factor))
         (error "schedule-spec :exponential requires explicit :factor (no magic default)"))
       (let ((sched
               (cond
                 (exp-base
                  (let ((base `(effect::%schedule-exponential ,exp-base ,factor)))
                    (if recurs `(effect:schedule-intersect ,base (effect::%schedule-recurs ,recurs)) base)))
                 (spaced
                  (let ((base `(effect::%schedule-spaced ,spaced)))
                    (if recurs `(effect:schedule-intersect ,base (effect::%schedule-recurs ,recurs)) base)))
                 (recurs    `(effect::%schedule-recurs ,recurs))
                 (once-p    '(effect::%schedule-once))
                 (forever-p '(effect::%schedule-forever))
                 (t (error "schedule-spec requires a base policy (:once, :forever, :recurs, :spaced, or :exponential)")))))
         (when max-dur    (setf sched `(effect::%schedule-up-to ,max-dur ,sched)))
         (when while-pred (setf sched `(effect::%schedule-while-input ,while-pred ,sched)))
         (when jitter-p   (setf sched `(effect::%schedule-jittered ,sched)))
         sched)))))
