;;;; cl/effect_sql/macros.lisp
;;;;
;;;; Compile-time / macroexpansion-time Turso `SqlMigrator` and `sqlx::Executor::describe()`
;;;; macros backed by host-only `libmandrill_comptime_v1` via
;;;; `mandrill-ffi:verify-turso-migrations-and-query`:
;;;;   - `def-migrations` (data-driven Turso DDL with auto-derived reversible `:down`, or raw SQL)
;;;;   - `with-migrations` (compile-time scoped migration catalog for query/CRUD definitions)
;;;;   - `def-turso-query` (flat HoneySQL queries with auto `:select` projection
;;;;     from `def-record :sql` + single-item `:order-by (:col :asc)`, OR raw named-parameter SQL)
;;;;   - `def-insert`, `def-update`, `def-delete` (flat static CRUD builders)
;;;;   - `tx-query-one`, `tx-exec`, `pool-query`, `pool-query-one`
;;;;   - `params` (variadic SQL parameter tuple builder)

(in-package #:effect-sql-internal)

(eval-when (:compile-toplevel :load-toplevel :execute)

  (defconstant +sql-double-quote+ #\")
  (defparameter *sql-whitespace* '(#\Space #\Tab #\Newline #\Return))
  (defparameter *sql-comparison-ops*
    '((:=    . "=")
      (:!=   . "!=")
      (:<    . "<")
      (:<=   . "<=")
      (:>    . ">")
      (:>=   . ">=")
      (:like . "LIKE")))
  (defparameter *sql-arithmetic-ops*
    '((:+ . "+")
      (:- . "-")
      (:* . "*")
      (:/ . "/")))
  (defparameter *sql-function-ops*
    '(:count :sum :min :max :avg :coalesce :lower :upper :length))
  (defparameter *sql-select-clause-keys*
    '(:select :select-distinct))
  (defparameter *sql-join-ops*
    '((:join      . "INNER JOIN")
      (:left-join . "LEFT JOIN")))
  (defvar *migration-registry* (make-hash-table :test 'eq))
  (defvar *query-param-schemas* (make-hash-table :test 'eq))
  (defvar *query-telemetry-meta* (make-hash-table :test 'eq))
  (defvar *active-migrations-stack* nil)

  (defun register-query-metadata (name query-id sql param-count col-count)
    "Retain compile-time query identity metadata for SQL telemetry without altering VerifiedQuery layout."
    (when (symbolp name)
      (setf (gethash name *query-telemetry-meta*)
            (list :name query-id
                  :sql sql
                  :param-count param-count
                  :col-count col-count)))
    query-id)

  (defun lookup-query-metadata (name)
    "Return retained SQL telemetry metadata plist for query symbol NAME, or NIL."
    (when (symbolp name) (gethash name *query-telemetry-meta*)))

  (defun push-active-migrations (catalog-sym)
    (push catalog-sym *active-migrations-stack*)
    catalog-sym)

  (defun pop-active-migrations ()
    (pop *active-migrations-stack*))

  (defun current-active-migrations ()
    (car *active-migrations-stack*))

  (defun register-query-params (name param-names)
    (when (symbolp name)
      (setf (gethash name *query-param-schemas*) param-names))
    param-names)

  (defun lookup-query-params (name)
    (when (symbolp name) (gethash name *query-param-schemas*)))

  (defun expand-variadic-sql-params (exprs)
    "Compile 0..N SQL parameter expressions into `Unit`, single value, or right-nested `Tuple`."
    (cond
      ((null exprs)       'coalton:Unit)
      ((null (cdr exprs)) (first exprs))
      (t (reduce (lambda (a b) `(coalton-prelude:Tuple ,a ,b)) exprs :from-end t))))

  (defun %normalize-sql-param-kw (kw context-name)
    (unless (symbolp kw)
      (%sql-compile-error "~A expected keyword parameter name, got ~S" context-name kw))
    (substitute #\_ #\- (string-downcase (symbol-name kw))))

  (defun expand-named-sql-params (query-sym kv-plist context-name)
    "Compile-time validate and reorder `:param val ...` against QUERY-SYM's declared SQL schema."
    (unless (symbolp query-sym)
      (%sql-compile-error "~A named parameters require a query symbol defined via def-turso-query/def-insert/def-update/def-delete, got ~S"
                          context-name query-sym))
    (multiple-value-bind (declared found-p) (gethash query-sym *query-param-schemas*)
      (unless found-p
        (%sql-compile-error "~A: no compile-time parameter schema registered for ~S (define it first with def-turso-query/def-insert/def-update/def-delete)"
                            context-name query-sym))
      (unless (evenp (length kv-plist))
        (%sql-compile-error "~A ~S named parameter plist must have even length, got ~S"
                            context-name query-sym kv-plist))
      (let ((supplied (make-hash-table :test 'equal)))
        (loop for (k v) on kv-plist by #'cddr
              for pname = (%normalize-sql-param-kw k context-name) do
                (unless (member pname declared :test #'string=)
                  (%sql-compile-error "~A ~S: unknown SQL parameter ~S (normalized ~S; declared: ~:[none~;~:*~{~A~^, ~}~])"
                                      context-name query-sym k pname declared))
                (when (nth-value 1 (gethash pname supplied))
                  (%sql-compile-error "~A ~S: duplicate SQL parameter ~S" context-name query-sym k))
                (setf (gethash pname supplied) v))
        (let ((missing (loop for pname in declared
                             unless (nth-value 1 (gethash pname supplied))
                               collect pname)))
          (when missing
            (%sql-compile-error "~A ~S: missing required SQL parameter(s) ~{~A~^, ~}"
                                context-name query-sym missing)))
        (expand-variadic-sql-params
         (loop for pname in declared collect (gethash pname supplied))))))

  (defun expand-sql-exec-call (fn-sym target query args label)
    "Expand `(tx-query-one|tx-exec|pool-query|pool-query-one target query [params...])` without repeating QUERY."
    (cond
      ((null args)
       (if (and (symbolp query) (nth-value 1 (gethash query *query-param-schemas*)))
           `(,fn-sym ,target ,query ,(expand-named-sql-params query nil label))
           `(,fn-sym ,target ,query coalton:Unit)))
      ((and (= (length args) 1) (not (keywordp (first args))))
       `(,fn-sym ,target ,query ,(first args)))
      ((keywordp (first args))
       `(,fn-sym ,target ,query ,(expand-named-sql-params query args label)))
      (t
       `(,fn-sym ,target ,query ,(expand-variadic-sql-params args)))))

  (defun %sql-compile-error (fmt &rest args)
    (error 'mandrill-ffi:mandrill-sql-compile-error
           :diagnostic (apply #'format nil fmt args)))

  (defun %non-blank-string-p (s)
    (and (stringp s) (plusp (length (string-trim *sql-whitespace* s)))))

  ;; Compile-time migration catalog registry ----------------------------------

  (defun register-migrations (name specs)
    (unless (symbolp name)
      (%sql-compile-error "Migration catalog name must be a symbol, got ~S" name))
    (setf (gethash name *migration-registry*) specs))

  (defun lookup-migrations (name) (gethash name *migration-registry*))

  (defun all-registered-migration-names ()
    (loop for k being the hash-keys of *migration-registry* collect k))

  ;; SQL identifier & literal helpers -----------------------------------------

  (defun %ascii-alpha-p (ch)
    (or (char<= #\A ch #\Z) (char<= #\a ch #\z)))

  (defun %ident-start-char-p (ch)    (or (%ascii-alpha-p ch) (char= ch #\_)))
  (defun %ident-continue-char-p (ch) (or (%ascii-alpha-p ch) (char<= #\0 ch #\9) (char= ch #\_)))

  (defun validate-sql-identifier (raw label)
    (unless (and (stringp raw) (plusp (length raw)))
      (%sql-compile-error "Invalid SQL ~A: expected non-empty identifier, got ~S" label raw))
    (unless (%ident-start-char-p (char raw 0))
      (%sql-compile-error "Invalid SQL ~A ~S: must start with ASCII letter or '_'" label raw))
    (loop for i from 1 below (length raw)
          for ch = (char raw i)
          unless (%ident-continue-char-p ch)
            do (%sql-compile-error "Invalid SQL ~A ~S: disallowed character ~S at index ~D"
                                   label raw ch i))
    raw)

  (defun sql-ident->string (designator label)
    (validate-sql-identifier
     (typecase designator
       (string designator)
       (symbol (substitute #\_ #\- (string-downcase (symbol-name designator))))
       (otherwise (%sql-compile-error "Invalid SQL ~A designator: ~S" label designator)))
     label))

  (defun %sql-qualified-ident->string (designator label)
    "Accept `:col` or `:tbl.col` (validating each dot-separated segment)."
    (let* ((raw (typecase designator
                  (string designator)
                  (symbol (substitute #\_ #\- (string-downcase (symbol-name designator))))
                  (otherwise (%sql-compile-error "Invalid SQL ~A: ~S" label designator))))
           (dot (position #\. raw)))
      (if dot
          (let ((lhs (validate-sql-identifier (subseq raw 0 dot) label))
                (rhs-raw (subseq raw (1+ dot))))
            (if (string= rhs-raw "*")
                (format nil "~A.*" lhs)
                (format nil "~A.~A" lhs (validate-sql-identifier rhs-raw label))))
          (validate-sql-identifier raw label))))

  (defun %sql-string-literal (s)
    (with-output-to-string (out)
      (write-char #\' out)
      (loop for ch across s do
        (if (char= ch #\')
            (write-string "''" out)
            (write-char ch out)))
      (write-char #\' out)))

  (defun %sql-default-literal (val)
    (cond
      ((eq val :null)              "NULL")
      ((eq val :current-timestamp) "CURRENT_TIMESTAMP")
      ((eq val :current-date)      "CURRENT_DATE")
      ((eq val :current-time)      "CURRENT_TIME")
      ((eq val :true)              "1")
      ((eq val :false)             "0")
      ((integerp val)              (format nil "~D" val))
      ((realp val)                 (format nil "~A" val))
      ((stringp val)               (%sql-string-literal val))
      ((and (consp val) (eq (car val) :raw) (stringp (second val))) (second val))
      (t (%sql-compile-error "Invalid SQL :default value ~S" val))))

  (defun %sql-fk-action (kw)
    (case kw
      (:cascade     "CASCADE")
      (:set-null    "SET NULL")
      (:set-default "SET DEFAULT")
      (:restrict    "RESTRICT")
      (:no-action   "NO ACTION")
      (otherwise (%sql-compile-error "Invalid SQL foreign-key action ~S" kw))))

  ;; Data-driven Turso DDL compiler (Migratus / Clojure style) ----------------

  (defun %compile-ddl-type (spec)
    "Compile canonical Turso storage-class keyword into SQL DDL type (ZERO synonym sprawl)."
    (cond
      ((stringp spec) spec)
      ((keywordp spec)
       (case spec
         (:integer "INTEGER")
         (:text    "TEXT")
         (:real    "REAL")
         (:blob    "BLOB")
         (:numeric "NUMERIC")
         (otherwise (%sql-compile-error "Unknown SQL DDL column type ~S (allowed: :integer :text :real :blob :numeric)" spec))))
      (t (%sql-compile-error "Invalid SQL DDL column type ~S" spec))))

  (defun %compile-ddl-column (spec)
    "Compile `(:col :type ...modifiers...)` into SQL column definition string."
    (unless (and (consp spec) (consp (cdr spec)))
      (%sql-compile-error "DDL column spec must be `(col-name type ...modifiers...)`, got ~S" spec))
    (let ((col  (sql-ident->string (first spec) "column"))
          (typ  (%compile-ddl-type (second spec)))
          (rest (cddr spec))
          (parts nil))
      (push col parts)
      (push typ parts)
      (loop while rest do
        (let ((tok (pop rest)))
          (case tok
            (:pk            (push "PRIMARY KEY" parts))
            (:autoincrement (push "AUTOINCREMENT" parts))
            (:not-null          (push "NOT NULL" parts))
            (:unique            (push "UNIQUE" parts))
            (:default
             (unless rest (%sql-compile-error "Column ~A :default requires a value" col))
             (push (format nil "DEFAULT ~A" (%sql-default-literal (pop rest))) parts))
            (:references
             (unless rest (%sql-compile-error "Column ~A :references requires (table col)" col))
             (let ((ref (pop rest)))
               (unless (and (consp ref) (= (length ref) 2))
                 (%sql-compile-error "Column ~A :references expects (table col), got ~S" col ref))
               (push (format nil "REFERENCES ~A(~A)"
                             (sql-ident->string (first ref) "referenced table")
                             (sql-ident->string (second ref) "referenced column"))
                     parts)))
            (:on-delete
             (unless rest (%sql-compile-error "Column ~A :on-delete requires action" col))
             (push (format nil "ON DELETE ~A" (%sql-fk-action (pop rest))) parts))
            (:on-update
             (unless rest (%sql-compile-error "Column ~A :on-update requires action" col))
             (push (format nil "ON UPDATE ~A" (%sql-fk-action (pop rest))) parts))
            (:check
             (unless rest (%sql-compile-error "Column ~A :check requires expression" col))
             (push (format nil "CHECK (~A)" (%compile-sql-expr (pop rest) t)) parts))
            (otherwise
             (%sql-compile-error "Unknown DDL column modifier ~S on column ~A" tok col)))))
      (format nil "~{~A~^ ~}" (nreverse parts))))

  (defun %compile-ddl-table-item (item)
    (unless (consp item)
      (%sql-compile-error "Invalid :create-table clause ~S" item))
    (case (first item)
      (:primary-key
       (let ((cols (mapcar (lambda (c) (sql-ident->string c "primary-key column")) (second item))))
         (format nil "PRIMARY KEY (~{~A~^, ~})" cols)))
      (:unique
       (let ((cols (mapcar (lambda (c) (sql-ident->string c "unique column")) (second item))))
         (format nil "UNIQUE (~{~A~^, ~})" cols)))
      (:foreign-key
       (let* ((cols (mapcar (lambda (c) (sql-ident->string c "foreign-key column")) (second item)))
              (opts (cddr item))
              (ref  (getf opts :references))
              (on-del (getf opts :on-delete))
              (on-upd (getf opts :on-update)))
         (unless (and (consp ref) (>= (length ref) 2))
           (%sql-compile-error ":foreign-key requires :references (table col...), got ~S" item))
         (let ((ref-tbl (sql-ident->string (first ref) "referenced table"))
               (ref-cols (mapcar (lambda (c) (sql-ident->string c "referenced column"))
                                 (if (consp (second ref)) (second ref) (cdr ref)))))
           (format nil "FOREIGN KEY (~{~A~^, ~}) REFERENCES ~A(~{~A~^, ~})~@[ ON DELETE ~A~]~@[ ON UPDATE ~A~]"
                   cols ref-tbl ref-cols
                   (when on-del (%sql-fk-action on-del))
                   (when on-upd (%sql-fk-action on-upd))))))
      (:check
       (format nil "CHECK (~A)" (%compile-sql-expr (second item) t)))
      (otherwise
       (%compile-ddl-column item))))

  (defun compile-ddl-op (op)
    "Compile a data-driven Turso DDL operation into `(values up-sql auto-down-sql)`.
     Uses native Turso DDL (`ALTER TABLE ... DROP COLUMN`, `RENAME COLUMN`, `CREATE SEQUENCE`)."
    (unless (consp op)
      (%sql-compile-error "Expected DDL op list `(:create-table|:add-column|...)`, got ~S" op))
    (case (first op)
      (:create-table
       (let* ((tbl (sql-ident->string (second op) "table"))
              (items (cddr op)))
         (when (null items)
           (%sql-compile-error ":create-table ~A requires at least one column" tbl))
         (values (format nil "CREATE TABLE ~A (~{~A~^, ~})"
                         tbl (mapcar #'%compile-ddl-table-item items))
                 (format nil "DROP TABLE ~A" tbl))))
      (:add-column
       (let* ((tbl (sql-ident->string (second op) "table"))
              (col-spec (cddr op))
              (col (sql-ident->string (first col-spec) "column")))
         (values (format nil "ALTER TABLE ~A ADD COLUMN ~A" tbl (%compile-ddl-column col-spec))
                 (format nil "ALTER TABLE ~A DROP COLUMN ~A" tbl col))))
      (:drop-column
       (let ((tbl (sql-ident->string (second op) "table"))
             (col (sql-ident->string (third op) "column")))
         (values (format nil "ALTER TABLE ~A DROP COLUMN ~A" tbl col) "")))
      (:rename-column
       (let ((tbl (sql-ident->string (second op) "table"))
             (old (sql-ident->string (third op) "column"))
             (new (sql-ident->string (fourth op) "column")))
         (values (format nil "ALTER TABLE ~A RENAME COLUMN ~A TO ~A" tbl old new)
                 (format nil "ALTER TABLE ~A RENAME COLUMN ~A TO ~A" tbl new old))))
      (:rename-table
       (let ((old (sql-ident->string (second op) "table"))
             (new (sql-ident->string (third op) "table")))
         (values (format nil "ALTER TABLE ~A RENAME TO ~A" old new)
                 (format nil "ALTER TABLE ~A RENAME TO ~A" new old))))
      (:create-index
       (let* ((idx (sql-ident->string (second op) "index"))
              (rest (cddr op))
              (tbl nil) (cols nil) (unique-p nil) (where-expr nil))
         (loop while rest do
           (let ((k (pop rest)))
             (case k
               (:on     (setf tbl (sql-ident->string (pop rest) "table")
                              cols (mapcar (lambda (c) (sql-ident->string c "index column")) (pop rest))))
               (:unique (setf unique-p (effect-internal:opt-true-p (pop rest))))
               (:where  (setf where-expr (pop rest)))
               (otherwise (%sql-compile-error "Unknown :create-index option ~S" k)))))
         (unless (and tbl cols)
           (%sql-compile-error ":create-index ~A requires :on table (cols...)" idx))
         (values (format nil "CREATE ~@[~A~]INDEX ~A ON ~A (~{~A~^, ~})~@[ WHERE ~A~]"
                         (when unique-p "UNIQUE ") idx tbl cols
                         (when where-expr (%compile-sql-expr where-expr t)))
                 (format nil "DROP INDEX ~A" idx))))
      (:create-sequence
       (let* ((seq (sql-ident->string (second op) "sequence"))
              (opts (cddr op))
              (start (getf opts :start))
              (inc   (getf opts :increment)))
         (values (format nil "CREATE SEQUENCE ~A~@[ START WITH ~D~]~@[ INCREMENT BY ~D~]"
                         seq start inc)
                 (format nil "DROP SEQUENCE ~A" seq))))
      (:raw
       (values (second op) (or (third op) "")))
      (:do
       (let ((ups nil) (downs nil))
         (dolist (sub (cdr op))
           (multiple-value-bind (u d) (compile-ddl-op sub)
             (push u ups)
             (when (%non-blank-string-p d) (push d downs))))
         (values (format nil "~{~A~^; ~}" (nreverse ups))
                 (format nil "~{~A~^; ~}" downs))))
      (otherwise
       (%sql-compile-error "Unknown Turso DDL operation ~S in ~S" (first op) op))))

  (defun %normalize-migration-description (desc)
    (cond
      ((stringp desc) desc)
      ((symbolp desc) (substitute #\_ #\- (string-downcase (symbol-name desc))))
      (t (%sql-compile-error "Migration description must be string or keyword, got ~S" desc))))

  (defun normalize-migration-entry (entry)
    "Normalize ONE canonical migration tuple `(version description ddl-op-or-sql [:down ...] [:reversible ...] [:no-tx ...])`."
    (etypecase entry
      (mandrill-ffi:sql-migration-spec entry)
      (list
       (unless (and (integerp (first entry)) (>= (length entry) 3))
         (%sql-compile-error "Migration entry must be `(version description ddl-op-or-sql [:down ...])`, got ~S" entry))
       (let* ((version (first entry))
              (description (%normalize-migration-description (second entry)))
              (op (third entry))
              (opts (cdddr entry)))
         (unless (evenp (length opts))
           (%sql-compile-error "Migration v~D trailing options must be key/value pairs, got ~S" version opts))
         (multiple-value-bind (up-sql auto-down)
             (if (stringp op) (values op "") (compile-ddl-op op))
           (let* ((down-raw (if (member :down opts) (getf opts :down) auto-down))
                  (down-sql (if (consp down-raw) (nth-value 0 (compile-ddl-op down-raw)) (or down-raw "")))
                  (reversible (if (member :reversible opts)
                                  (effect-internal:opt-true-p (getf opts :reversible))
                                  (%non-blank-string-p down-sql)))
                  (no-tx (effect-internal:opt-true-p (getf opts :no-tx nil))))
             (unless (plusp version)
               (%sql-compile-error "Migration entry requires positive integer version, got ~S" version))
             (unless (%non-blank-string-p description)
               (%sql-compile-error "Migration v~D requires non-empty description" version))
             (unless (%non-blank-string-p up-sql)
               (%sql-compile-error "Migration v~D produced empty up SQL" version))
             (mandrill-ffi:make-sql-migration-spec
              :version version :description description
              :up-sql up-sql :down-sql down-sql
              :reversible reversible :no-tx no-tx)))))))

  (defun %resolve-migrations-arg (migrations-ref context-name)
    (let ((ref (or migrations-ref (current-active-migrations))))
      (cond
        ((null ref)
         (%sql-compile-error "~A requires :migrations catalog (or enclosing sql:with-migrations)" context-name))
        ((symbolp ref)
         (or (lookup-migrations ref)
             (%sql-compile-error
              "Unknown migration catalog ~S referenced by ~A (define it first with effect-sql:def-migrations)"
              ref context-name)))
        ((consp ref)
         (mapcar #'normalize-migration-entry ref))
        (t (%sql-compile-error "Invalid :migrations value ~S in ~A" ref context-name)))))

  ;; HoneySQL-style data-driven query compiler --------------------------------

  (defun %param-kw-name (kw)
    "If KW is a `:$foo` bound-parameter keyword, return normalized `\"foo\"`; else NIL."
    (when (keywordp kw)
      (let ((s (symbol-name kw)))
        (when (and (> (length s) 1) (char= (char s 0) #\$))
          (validate-sql-identifier (substitute #\_ #\- (string-downcase (subseq s 1)))
                                   "SQL parameter")))))

  (defun %compile-sql-expr (expr &optional top-level)
    "Compile a HoneySQL-style Lisp expression into Turso SQL with `:named` parameters."
    (cond
      ((eq expr :*)    "*")
      ((eq expr :null) "NULL")
      ((eq expr :true) "1")
      ((eq expr :false) "0")
      ((%param-kw-name expr)
       (format nil ":~A" (%param-kw-name expr)))
      ((keywordp expr)
       (%sql-qualified-ident->string expr "column/identifier"))
      ((integerp expr) (format nil "~D" expr))
      ((realp expr)    (format nil "~A" expr))
      ((stringp expr)  (%sql-string-literal expr))
      ((consp expr)
       (let ((op (first expr))
             (args (cdr expr)))
         (flet ((wrap (s) (if top-level s (format nil "(~A)" s))))
           (case op
             (:param
              (format nil ":~A" (sql-ident->string (first args) "SQL parameter")))
             (:raw
              (unless (and (stringp (first args)) (null (cdr args)))
                (%sql-compile-error "(:raw ...) requires a single SQL string, got ~S" expr))
              (first args))
             (:as
              (format nil "~A AS ~A"
                      (%compile-sql-expr (first args) t)
                      (sql-ident->string (second args) "alias")))
             (:and
              (wrap (format nil "~{~A~^ AND ~}"
                            (mapcar (lambda (a) (%compile-sql-expr a nil)) args))))
             (:or
              (wrap (format nil "~{~A~^ OR ~}"
                            (mapcar (lambda (a) (%compile-sql-expr a nil)) args))))
             (:not
              (wrap (format nil "NOT ~A" (%compile-sql-expr (first args) nil))))
             (:is-null
              (wrap (format nil "~A IS NULL" (%compile-sql-expr (first args) nil))))
             (:is-not-null
              (wrap (format nil "~A IS NOT NULL" (%compile-sql-expr (first args) nil))))
             (:between
              (wrap (format nil "~A BETWEEN ~A AND ~A"
                            (%compile-sql-expr (first args) nil)
                            (%compile-sql-expr (second args) nil)
                            (%compile-sql-expr (third args) nil))))
             (:in
              (let ((items (second args)))
                (wrap (format nil "~A IN (~{~A~^, ~})"
                              (%compile-sql-expr (first args) nil)
                              (mapcar (lambda (v) (%compile-sql-expr v nil)) items)))))
             (otherwise
              (let ((cmp-entry   (assoc op *sql-comparison-ops* :test #'eq))
                    (arith-entry (assoc op *sql-arithmetic-ops* :test #'eq)))
                (cond
                  (cmp-entry
                   (wrap (format nil "~A ~A ~A"
                                 (%compile-sql-expr (first args) nil)
                                 (cdr cmp-entry)
                                 (%compile-sql-expr (second args) nil))))
                  (arith-entry
                   (wrap (format nil "~{~A~^ ~A ~}"
                                 (loop for (x . more) on args
                                       collect (%compile-sql-expr x nil)
                                       when more collect (cdr arith-entry)))))
                  ((member op *sql-function-ops* :test #'eq)
                   (format nil "~A(~{~A~^, ~})"
                           (string-upcase (symbol-name op))
                           (mapcar (lambda (a) (%compile-sql-expr a t)) args)))
                  (t
                   (%sql-compile-error "Unknown HoneySQL expression operator ~S in ~S" op expr)))))))))
      (t (%sql-compile-error "Invalid HoneySQL expression ~S" expr))))

  (defun %compile-table-ref (ref)
    (cond
      ((or (keywordp ref) (stringp ref) (symbolp ref))
       (sql-ident->string ref "table"))
      ((and (consp ref) (= (length ref) 2))
       (format nil "~A ~A"
               (sql-ident->string (first ref) "table")
               (sql-ident->string (second ref) "table alias")))
      (t (%sql-compile-error "Invalid :from / :join table reference ~S" ref))))

  (defun %compile-select-items (spec)
    (cond
      ((and (consp spec) (keywordp (first spec))
            (or (member (first spec) *sql-function-ops* :test #'eq)
                (member (first spec) '(:as :raw) :test #'eq)))
       (list (%compile-sql-expr spec t)))
      ((consp spec)
       (mapcar (lambda (item) (%compile-sql-expr item t)) spec))
      (t (list (%compile-sql-expr spec t)))))

  (defun %compile-order-item (item)
    (cond
      ((and (consp item) (= (length item) 2))
       (let ((dir (case (second item)
                    (:asc  "ASC")
                    (:desc "DESC")
                    (otherwise (%sql-compile-error ":order-by direction must be :asc or :desc, got ~S" (second item))))))
         (format nil "~A ~A" (%compile-sql-expr (first item) t) dir)))
      (t (%compile-sql-expr item t))))

  (defun %compile-join-clause (join-kind spec)
    (unless (and (consp spec) (>= (length spec) 3) (eq (second spec) :on))
      (%sql-compile-error "~S expects `(table :on expr)`, got ~S" join-kind spec))
    (let ((join-entry (assoc join-kind *sql-join-ops* :test #'eq)))
      (unless join-entry
        (%sql-compile-error "Unknown SQL join kind ~S" join-kind))
      (format nil "~A ~A ON ~A"
              (cdr join-entry)
              (%compile-table-ref (first spec))
              (%compile-sql-expr (third spec) t))))

  (defun %resolve-projected-row-keywords (row-type context-name)
    "Resolve registered `def-record :sql` column names into validated HoneySQL column keywords."
    (let* ((row-sym (if (consp row-type) (first row-type) row-type))
           (cols    (and (symbolp row-sym) (effect-internal:lookup-sql-row-columns row-sym))))
      (unless (and cols (consp cols))
        (%sql-compile-error
         "~A cannot auto-project :select for :row ~S: no SQL row columns registered via `(def-record ~S (:derive (:sql ...)) ...)`"
         context-name row-type row-type))
      (mapcar (lambda (col)
                (intern (string-upcase (validate-sql-identifier col "projected :row column")) :keyword))
              cols)))

  (defun %prepare-honeysql-query (query-form row-type context-name)
    "Inject auto-projected `:select` columns from `def-record :sql` when `:select` is omitted
     or explicitly `:row` (or `:select-distinct :row`)."
    (unless (and (consp query-form) (evenp (length query-form)))
      (%sql-compile-error "~A HoneySQL query must be a keyword plist, got ~S" context-name query-form))
    (let ((has-head nil)
          (rebuilt nil))
      (loop for (k v) on query-form by #'cddr do
        (cond
          ((member k *sql-select-clause-keys* :test #'eq)
           (setf has-head t)
           (push k rebuilt)
           (push (if (eq v :row)
                     (%resolve-projected-row-keywords row-type context-name)
                     v)
                 rebuilt))
          ((eq k :delete-from)
           (setf has-head t)
           (push k rebuilt)
           (push v rebuilt))
          (t
           (push k rebuilt)
           (push v rebuilt))))
      (let ((ordered (nreverse rebuilt)))
        (if has-head
            ordered
            (list* :select (%resolve-projected-row-keywords row-type context-name) ordered)))))

  (defun compile-honeysql-query (form context-name)
    "Compile a Clojure/HoneySQL-style query plist into parameterized Turso SQL."
    (unless (and (consp form) (evenp (length form)))
      (%sql-compile-error "~A HoneySQL query must be a keyword plist, got ~S" context-name form))
    (let ((parts nil))
      (loop for (k v) on form by #'cddr do
        (case k
          (:select
           (push (format nil "SELECT ~{~A~^, ~}" (%compile-select-items v)) parts))
          (:select-distinct
           (push (format nil "SELECT DISTINCT ~{~A~^, ~}" (%compile-select-items v)) parts))
          (:delete-from
           (push (format nil "DELETE FROM ~A" (sql-ident->string v "table")) parts))
          (:from
           (push (format nil "FROM ~A" (%compile-table-ref v)) parts))
          (:where
           (push (format nil "WHERE ~A" (%compile-sql-expr v t)) parts))
          (:group-by
           (let ((cols (if (consp v) v (list v))))
             (push (format nil "GROUP BY ~{~A~^, ~}"
                           (mapcar (lambda (c) (%compile-sql-expr c t)) cols))
                   parts)))
          (:having
           (push (format nil "HAVING ~A" (%compile-sql-expr v t)) parts))
          (:order-by
           (let ((items (cond
                          ((and (consp v)
                                (= (length v) 2)
                                (member (second v) '(:asc :desc) :test #'eq))
                           (list v))
                          ((consp v) v)
                          (t (list v)))))
             (push (format nil "ORDER BY ~{~A~^, ~}" (mapcar #'%compile-order-item items)) parts)))
          (:limit
           (push (format nil "LIMIT ~A" (%compile-sql-expr v t)) parts))
          (:offset
           (push (format nil "OFFSET ~A" (%compile-sql-expr v t)) parts))
          (:returning
           (push (format nil "RETURNING ~{~A~^, ~}"
                         (mapcar (lambda (c) (sql-ident->string c ":returning column")) v))
                 parts))
          (otherwise
           (if (assoc k *sql-join-ops* :test #'eq)
               (if (and (consp v) (consp (first v)) (eq (second (first v)) :on))
                   (dolist (j v) (push (%compile-join-clause k j) parts))
                   (push (%compile-join-clause k v) parts))
               (%sql-compile-error "~A: unknown HoneySQL clause ~S" context-name k)))))
      (format nil "~{~A~^ ~}" (nreverse parts))))

  ;; Parameter spec validation & Coalton tuple type assembly ------------------

  (defun %parse-typed-bindings (bindings kind-label context-name)
    (unless (listp bindings)
      (%sql-compile-error "~A ~A must be a list of (name Type) pairs, got ~S"
                          context-name kind-label bindings))
    (let ((seen (make-hash-table :test 'equal))
          (out nil))
      (dolist (entry bindings (nreverse out))
        (unless (and (consp entry) (consp (cdr entry)) (null (cddr entry)))
          (%sql-compile-error "Invalid ~A entry ~S in ~A: expected (name Type)"
                              kind-label entry context-name))
        (let* ((ident (sql-ident->string (first entry) kind-label))
               (key (string-downcase ident)))
          (when (gethash key seen)
            (%sql-compile-error "Duplicate ~A name ~S in ~A" kind-label ident context-name))
          (setf (gethash key seen) t)
          (push (cons ident (effect-internal:resolve-type-spec (second entry))) out)))))

  (defun params-spec->coalton-type (parsed-bindings)
    (let ((types (mapcar #'cdr parsed-bindings)))
      (cond
        ((null types) 'coalton:Unit)
        ((null (cdr types)) (first types))
        (t (reduce (lambda (a b) `(coalton-prelude:Tuple ,a ,b)) types :from-end t)))))

  ;; Named SQL parameter scanner & deterministic rewriter (`:name` -> `?1..N`) -

  (defun rewrite-named-sql-params (sql parsed-params context-name)
    "Rewrite `:param` to `?1..?N` while skipping `'...'`, quoted identifiers, `--`, `/* */`, and `::`."
    (unless (%non-blank-string-p sql)
      (%sql-compile-error "~A requires a non-empty SQL string" context-name))
    (let ((index-map (make-hash-table :test 'equal))
          (used-map (make-hash-table :test 'equal))
          (declared-names (mapcar #'car parsed-params))
          (len (length sql))
          (i 0))
      (loop for entry in parsed-params for pos from 1
            do (setf (gethash (string-downcase (car entry)) index-map) pos))
      (flet ((scan-quoted (quote-ch out)
               (write-char quote-ch out)
               (incf i)
               (loop while (< i len)
                     for c = (char sql i)
                     do (write-char c out)
                        (incf i)
                        (when (char= c quote-ch)
                          (if (and (< i len) (char= (char sql i) quote-ch))
                              (progn (write-char quote-ch out) (incf i))
                              (return))))))
        (let ((rewritten
                (with-output-to-string (out)
                  (loop while (< i len)
                        for ch = (char sql i)
                        for next = (and (< (1+ i) len) (char sql (1+ i)))
                        do (cond
                             ((or (char= ch #\') (char= ch +sql-double-quote+))
                              (scan-quoted ch out))
                             ((and (char= ch #\-) (eql next #\-))
                              (write-string "--" out)
                              (incf i 2)
                              (loop while (< i len)
                                    for c = (char sql i)
                                    do (write-char c out) (incf i)
                                       (when (char= c #\Newline) (return))))
                             ((and (char= ch #\/) (eql next #\*))
                              (write-string "/*" out)
                              (incf i 2)
                              (loop while (< i len) do
                                (if (and (char= (char sql i) #\*)
                                         (< (1+ i) len)
                                         (char= (char sql (1+ i)) #\/))
                                    (progn (write-string "*/" out) (incf i 2) (return))
                                    (progn (write-char (char sql i) out) (incf i)))))
                             ((and (char= ch #\:) (eql next #\:))
                              (write-string "::" out)
                              (incf i 2))
                             ((and (char= ch #\:)
                                   next
                                   (%ident-start-char-p next)
                                   (or (zerop i)
                                       (let ((prev (char sql (1- i))))
                                         (and (not (char= prev #\:))
                                              (not (%ident-continue-char-p prev))))))
                              (let* ((start (1+ i))
                                     (end (loop for p from start below len
                                                while (%ident-continue-char-p (char sql p))
                                                finally (return p)))
                                     (pname (subseq sql start end))
                                     (pkey (string-downcase pname))
                                     (idx (gethash pkey index-map)))
                                (unless idx
                                  (%sql-compile-error
                                   "Unknown named SQL parameter :~A in ~A (declared params: ~:[none~;~:*~{~A~^, ~}~])"
                                   pname context-name declared-names))
                                (setf (gethash pkey used-map) t)
                                (format out "?~D" idx)
                                (setf i end)))
                             (t
                              (write-char ch out)
                              (incf i)))))))
          (let ((unused (loop for (pname . nil) in parsed-params
                              unless (gethash (string-downcase pname) used-map)
                                collect pname)))
            (when unused
              (%sql-compile-error "Unused declared SQL parameter(s) ~{~A~^, ~} in ~A"
                                  unused context-name)))
          rewritten))))

  ;; Static CRUD SQL builders (`def-insert`, `def-update`, `def-delete`) ------

  (defun %parse-returning-cols (returning context-name)
    (when returning
      (unless (listp returning)
        (%sql-compile-error "~A :returning must be a list of column identifiers, got ~S"
                            context-name returning))
      (mapcar (lambda (c) (sql-ident->string c ":returning column")) returning)))

  (defun build-insert-sql (table parsed-columns returning-cols)
    (format nil "INSERT INTO ~A (~{~A~^, ~}) VALUES (~{?~D~^, ~})~@[ RETURNING ~{~A~^, ~}~]"
            table
            (mapcar #'car parsed-columns)
            (loop for idx from 1 to (length parsed-columns) collect idx)
            returning-cols))

  (defun build-update-sql (table parsed-set-cols parsed-where-cols returning-cols)
    (let ((set-parts (loop for (col . nil) in parsed-set-cols for idx from 1
                           collect (format nil "~A = ?~D" col idx)))
          (where-parts (loop for (col . nil) in parsed-where-cols
                             for idx from (1+ (length parsed-set-cols))
                             collect (format nil "~A = ?~D" col idx))))
      (format nil "UPDATE ~A SET ~{~A~^, ~}~@[ WHERE ~{~A~^ AND ~}~]~@[ RETURNING ~{~A~^, ~}~]"
              table set-parts where-parts returning-cols)))

  (defun build-delete-sql (table parsed-where-cols returning-cols)
    (let ((where-parts (loop for (col . nil) in parsed-where-cols for idx from 1
                             collect (format nil "~A = ?~D" col idx))))
      (format nil "DELETE FROM ~A~@[ WHERE ~{~A~^ AND ~}~]~@[ RETURNING ~{~A~^, ~}~]"
              table where-parts returning-cols)))

  ;; Flat & parenthesized option normalization --------------------------------

  (defparameter *query-meta-option-keys*
    '(:migrations :params :row :verify-reversibility :export :sql))

  (defun %normalize-crud-options (macro-label name args)
    "Accept ONE canonical flat keyword form `(def-insert foo :table ... :columns ...)`."
    (unless (and (consp args) (keywordp (first args)) (evenp (length args)))
      (%sql-compile-error "~A ~A expects flat keyword options `:table ...`, got ~S"
                          macro-label name args))
    args)

  (defun %parse-turso-query-forms (name args)
    "Parse ONE canonical flat form `(def-turso-query name :row Row :from :tbl :where ...)`
     or `(def-turso-query name :row Row :params (...) \"SELECT ...\")`.
     Returns `(values options query-spec)`."
    (unless (and (consp args) (or (keywordp (first args)) (and (= (length args) 1) (stringp (first args)))))
      (%sql-compile-error
       "def-turso-query ~A expects flat `(def-turso-query name :row ... :from ...)` or SQL string, got ~S"
       name args))
    (let ((plist args)
          (trailing-sql nil))
      (when (and (oddp (length args)) (stringp (car (last args))))
        (setf trailing-sql (car (last args))
              plist (butlast args)))
      (unless (evenp (length plist))
        (%sql-compile-error "def-turso-query ~A flat keyword form must have even key/value pairs, got ~S"
                            name args))
      (let ((meta-opts nil)
            (query-opts nil)
            (sql-opt nil))
        (loop for (k v) on plist by #'cddr do
          (cond
            ((eq k :sql)
             (when (or sql-opt trailing-sql)
               (%sql-compile-error "def-turso-query ~A specified duplicate SQL string" name))
             (setf sql-opt v))
            ((member k *query-meta-option-keys* :test #'eq)
             (push k meta-opts)
             (push v meta-opts))
            (t
             (push k query-opts)
             (push v query-opts))))
        (let ((ordered-meta  (nreverse meta-opts))
              (ordered-query (nreverse query-opts))
              (raw-sql       (or sql-opt trailing-sql)))
          (when (and raw-sql ordered-query)
            (%sql-compile-error "def-turso-query ~A cannot combine raw SQL string with HoneySQL clauses ~S"
                                name ordered-query))
          (unless (or raw-sql ordered-query)
            (%sql-compile-error "def-turso-query ~A requires HoneySQL clauses or a SQL string" name))
          (values ordered-meta (or raw-sql ordered-query))))))

  ;; Macro expanders ----------------------------------------------------------

  (defun %coalton-list-form (item-forms)
    (reduce (lambda (item acc) `(coalton:Cons ,item ,acc))
            item-forms :from-end t :initial-value 'coalton:Nil))

  (defun %validate-query-macro-args (macro-label name options)
    (unless (symbolp name)
      (%sql-compile-error "~A name must be a symbol, got ~S" macro-label name))
    (unless (and (listp options) (evenp (length options)))
      (%sql-compile-error "~A ~A options must be a keyword plist, got ~S"
                          macro-label name options)))

  (defun %opt-verify-rev (options)
    (if (member :verify-reversibility options)
        (effect-internal:opt-true-p (getf options :verify-reversibility))
        t))

  (defun %verify-and-emit-query (name specs sql parsed-params row-type verify-rev &key (export :auto))
    (let ((params-type (params-spec->coalton-type parsed-params))
          (param-names (mapcar (lambda (p) (string-downcase (car p))) parsed-params))
          (query-id    (string-downcase (symbol-name name))))
      (multiple-value-bind (param-count col-count non-null-mask)
          (mandrill-ffi:verify-turso-migrations-and-query
           specs :query-sql sql :expected-params (length parsed-params)
                 :verify-reversibility verify-rev)
        (register-query-params name param-names)
        (register-query-metadata name query-id sql param-count col-count)
        (effect-internal:maybe-wrap-export
         export (list name)
         `(cl:progn
            (cl:eval-when (:compile-toplevel :load-toplevel :execute)
              (effect-sql-internal:register-query-params ',name ',param-names)
              (effect-sql-internal::register-query-metadata
               ',name ,query-id ,sql ,param-count ,col-count))
            (coalton:coalton-toplevel
              (coalton:declare ,name (effect-sql:VerifiedQuery ,params-type ,row-type))
              (coalton:define ,name
                (effect-sql::%make-verified-query ,sql ,param-count ,col-count ,non-null-mask))))))))

  (defun expand-def-migrations (name entries &key (export :auto))
    (unless (symbolp name)
      (%sql-compile-error "def-migrations name must be a symbol, got ~S" name))
    (let ((export-opt export)
          (items entries))
      (when (and (consp items) (eq (first items) :export))
        (setf export-opt (second items) items (cddr items)))
      (when (null items)
        (%sql-compile-error "def-migrations ~A requires at least one migration entry" name))
      (let ((specs (mapcar #'normalize-migration-entry items)))
        (mandrill-ffi:verify-turso-migrations-and-query specs :verify-reversibility t)
        (register-migrations name specs)
        (let ((spec-forms
                (loop for s in specs
                      collect `(mandrill-ffi:make-sql-migration-spec
                                :version ,(mandrill-ffi:sql-migration-spec-version s)
                                :description ,(mandrill-ffi:sql-migration-spec-description s)
                                :up-sql ,(mandrill-ffi:sql-migration-spec-up-sql s)
                                :down-sql ,(mandrill-ffi:sql-migration-spec-down-sql s)
                                :reversible ,(mandrill-ffi:sql-migration-spec-reversible s)
                                :no-tx ,(mandrill-ffi:sql-migration-spec-no-tx s))))
              (entry-forms
                (loop for s in specs
                      collect `(effect-sql:make-sql-migration-entry
                                ,(mandrill-ffi:sql-migration-spec-version s)
                                ,(mandrill-ffi:sql-migration-spec-description s)
                                ,(mandrill-ffi:sql-migration-spec-up-sql s)
                                ,(mandrill-ffi:sql-migration-spec-down-sql s)
                                ,(if (mandrill-ffi:sql-migration-spec-reversible s) 'coalton:True 'coalton:False)
                                ,(if (mandrill-ffi:sql-migration-spec-no-tx s) 'coalton:True 'coalton:False)))))
          (effect-internal:maybe-wrap-export
           export-opt (list name)
           `(cl:progn
              (cl:eval-when (:compile-toplevel :load-toplevel :execute)
                (effect-sql-internal:register-migrations ',name (cl:list ,@spec-forms)))
              (coalton:coalton-toplevel
                (coalton:declare ,name effect-sql:MigrationCatalog)
                (coalton:define ,name
                  (effect-sql:make-migration-catalog ,(%coalton-list-form entry-forms))))))))))

  (defun expand-def-turso-query (name options query-spec)
    (%validate-query-macro-args "def-turso-query" name options)
    (let* ((specs (%resolve-migrations-arg (getf options :migrations) name))
           (parsed-params (%parse-typed-bindings (getf options :params nil) ":params" name))
           (row-type (effect-internal:resolve-type-spec
                      (or (getf options :row) 'effect-sql:SqlRow)))
           (raw-sql (if (stringp query-spec)
                        query-spec
                        (compile-honeysql-query
                         (%prepare-honeysql-query query-spec row-type name)
                         name)))
           (rewritten-sql (rewrite-named-sql-params raw-sql parsed-params name)))
      (%verify-and-emit-query name specs rewritten-sql parsed-params row-type
                              (%opt-verify-rev options)
                              :export (getf options :export :auto))))

  (defun expand-def-insert (name options)
    (%validate-query-macro-args "def-insert" name options)
    (let* ((specs (%resolve-migrations-arg (getf options :migrations) name))
           (table (sql-ident->string (getf options :table) ":table"))
           (parsed-cols (%parse-typed-bindings (getf options :columns) ":columns" name))
           (returning-cols (%parse-returning-cols (getf options :returning) name))
           (row-type (effect-internal:resolve-type-spec
                      (or (getf options :row)
                          (if returning-cols 'effect-sql:SqlRow 'coalton:Unit)))))
      (when (null parsed-cols)
        (%sql-compile-error "def-insert ~A requires at least one column in :columns" name))
      (%verify-and-emit-query name specs (build-insert-sql table parsed-cols returning-cols)
                              parsed-cols row-type (%opt-verify-rev options)
                              :export (getf options :export :auto))))

  (defun expand-def-update (name options)
    (%validate-query-macro-args "def-update" name options)
    (let* ((specs (%resolve-migrations-arg (getf options :migrations) name))
           (table (sql-ident->string (getf options :table) ":table"))
           (parsed-set (%parse-typed-bindings (getf options :set) ":set" name))
           (parsed-where (%parse-typed-bindings (getf options :where) ":where" name))
           (returning-cols (%parse-returning-cols (getf options :returning) name))
           (row-type (effect-internal:resolve-type-spec
                      (or (getf options :row)
                          (if returning-cols 'effect-sql:SqlRow 'coalton:Unit)))))
      (when (null parsed-set)
        (%sql-compile-error "def-update ~A requires at least one column in :set" name))
      (%verify-and-emit-query name specs (build-update-sql table parsed-set parsed-where returning-cols)
                              (append parsed-set parsed-where) row-type (%opt-verify-rev options)
                              :export (getf options :export :auto))))

  (defun expand-def-delete (name options)
    (%validate-query-macro-args "def-delete" name options)
    (let* ((specs (%resolve-migrations-arg (getf options :migrations) name))
           (table (sql-ident->string (getf options :table) ":table"))
           (parsed-where (%parse-typed-bindings (getf options :where) ":where" name))
           (returning-cols (%parse-returning-cols (getf options :returning) name))
           (row-type (effect-internal:resolve-type-spec
                      (or (getf options :row)
                          (if returning-cols 'effect-sql:SqlRow 'coalton:Unit)))))
      (%verify-and-emit-query name specs (build-delete-sql table parsed-where returning-cols)
                              parsed-where row-type (%opt-verify-rev options)
                              :export (getf options :export :auto)))))

;;; Public macros in `#:effect-sql` -------------------------------------------

(cl:in-package #:effect-sql)

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun lookup-migrations (name)
    (effect-sql-internal:lookup-migrations name)))

(cl:defmacro def-migrations (name cl:&body migration-entries)
  "Register and compile-time verify a versioned reversible Turso migration catalog.
   Accepts data-driven Clojure/Migratus DDL ops (`:create-table`, `:add-column`,
   `:rename-column`, `:rename-table`, `:create-index`, `:create-sequence`, `:do`)
   with automatic Turso-native reversible `:down`, or raw SQL strings."
  (effect-sql-internal:expand-def-migrations name migration-entries))

(cl:defmacro with-migrations (catalog cl:&body body)
  "Scope CATALOG as the compile-time `:migrations` default for enclosed
   `def-turso-query`, `def-insert`, `def-update`, and `def-delete` forms."
  `(cl:progn
     (cl:eval-when (:compile-toplevel :load-toplevel :execute)
       (effect-sql-internal:push-active-migrations ',catalog))
     ,@body
     (cl:eval-when (:compile-toplevel :load-toplevel :execute)
       (effect-sql-internal:pop-active-migrations))))

(cl:defmacro def-turso-query (name cl:&body args)
  "Compile-time verify a flat HoneySQL data-driven query OR raw named-parameter Turso SQL
   via `sqlx::Executor::describe()`.
   Auto-projects `:select` from `def-record :sql` when omitted or `:select :row`."
  (cl:multiple-value-bind (options query-spec)
      (effect-sql-internal::%parse-turso-query-forms name args)
    (effect-sql-internal:expand-def-turso-query name options query-spec)))

(cl:defmacro def-insert (name cl:&body args)
  "Compile-time verified Turso `INSERT` builder via `sqlx::Executor::describe()`."
  (effect-sql-internal:expand-def-insert
   name (effect-sql-internal::%normalize-crud-options "def-insert" name args)))

(cl:defmacro def-update (name cl:&body args)
  "Compile-time verified Turso `UPDATE` builder via `sqlx::Executor::describe()`."
  (effect-sql-internal:expand-def-update
   name (effect-sql-internal::%normalize-crud-options "def-update" name args)))

(cl:defmacro def-delete (name cl:&body args)
  "Compile-time verified Turso `DELETE` builder via `sqlx::Executor::describe()`."
  (effect-sql-internal:expand-def-delete
   name (effect-sql-internal::%normalize-crud-options "def-delete" name args)))

(cl:defmacro sql-params (cl:&rest exprs)
  "Variadic SQL parameter tuple builder (`(sql:sql-params)` -> `Unit`, `(sql:sql-params a b c ...)` -> nested `Tuple`)."
  (effect-sql-internal:expand-variadic-sql-params exprs))

(cl:defmacro tx-query (tx query cl:&rest kv-params)
  "Execute verified multi-row query in `tx` with compile-time-checked named/variadic parameters."
  (effect-sql-internal:expand-sql-exec-call 'effect-sql:exec-query tx query kv-params "sql:tx-query"))

(cl:defmacro tx-query-one (tx query cl:&rest kv-params)
  "Execute verified single-row query in `tx` with compile-time-checked named/variadic parameters."
  (effect-sql-internal:expand-sql-exec-call 'effect-sql:exec-query-one tx query kv-params "sql:tx-query-one"))

(cl:defmacro tx-exec (tx query cl:&rest kv-params)
  "Execute verified DML/DDL statement in `tx` with compile-time-checked named/variadic parameters."
  (effect-sql-internal:expand-sql-exec-call 'effect-sql:exec-statement tx query kv-params "sql:tx-exec"))

(cl:defmacro pool-query (pool query cl:&rest kv-params)
  "Execute verified query directly on `pool` (`sql-pool-query-async`) with compile-time-checked parameters."
  (effect-sql-internal:expand-sql-exec-call 'effect-sql:pool-exec-query pool query kv-params "sql:pool-query"))

(cl:defmacro pool-query-one (pool query cl:&rest kv-params)
  "Execute verified single-row query directly on `pool` (`sql-pool-query-async`) with compile-time-checked parameters."
  (effect-sql-internal:expand-sql-exec-call 'effect-sql:pool-exec-query-one pool query kv-params "sql:pool-query-one"))
