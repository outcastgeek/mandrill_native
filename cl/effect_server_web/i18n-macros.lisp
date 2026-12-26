;;;; cl/effect_server_web/i18n-macros.lisp
;;;;
;;;; Compile-time `MessageContract` validation macros (`def-i18n-catalog` and
;;;; `i18n-check-message`), rejecting unknown keys, missing/extra/duplicate args,
;;;; malformed `{placeholder}` syntax, and literal type mismatches at macroexpansion
;;;; time with `mandrill-i18n-compile-error` (Negative Proof #21).

(in-package #:effect-server-web-internal)

(eval-when (:compile-toplevel :load-toplevel :execute)

  ;; Condition, contract structs, & registry ----------------------------------

  (define-condition mandrill-i18n-compile-error (mandrill-ffi:mandrill-compile-error)
    ((catalog-name :initarg :catalog-name :initform nil :reader i18n-error-catalog-name)
     (message-key  :initarg :message-key  :initform nil :reader i18n-error-message-key))
    (:report (lambda (c stream)
               (format stream "Compile-time i18n MessageContract verification failed~@[ (catalog ~S)~]~@[ (key ~S)~]: ~A"
                       (i18n-error-catalog-name c)
                       (i18n-error-message-key c)
                       (mandrill-ffi:mandrill-compile-error-diagnostic c)))))

  (defun i18n-error-diagnostic (condition)
    (mandrill-ffi:mandrill-compile-error-diagnostic condition))

  (defun %i18n-compile-error (catalog-name message-key fmt &rest args)
    (error 'mandrill-i18n-compile-error
           :catalog-name catalog-name
           :message-key message-key
           :diagnostic (apply #'format nil fmt args)))

  (defstruct (i18n-message-contract
              (:constructor make-i18n-message-contract (&key (key "") (params nil) (messages nil))))
    (key "" :type string)
    (params nil :type list)
    (messages nil :type list))

  ;; Authoritative `serde_json` default recursion limit used when validating JSON locale files.
  (defconstant +serde-json-recursion-limit+ 128)

  (defstruct (i18n-catalog-spec
              (:constructor make-i18n-catalog-spec
                  (&key name (default-locale "") (dir nil) (contracts nil))))
    (name nil :type symbol)
    (default-locale "" :type string)
    (dir nil :type (or null string))
    (contracts nil :type list))

  (defstruct (bound-message
              (:constructor make-bound-message (&key catalog-name (key "") (args nil))))
    (catalog-name nil :type symbol)
    (key "" :type string)
    (args nil :type list))

  (defvar *i18n-catalogs* (make-hash-table :test 'eq))
  (defvar *package-i18n-catalogs* (make-hash-table :test 'eq))

  (defun find-i18n-catalog (name) (gethash name *i18n-catalogs*))
  (defun find-package-i18n-catalog (pkg)
    (let ((p (if (packagep pkg) pkg (find-package pkg))))
      (when p (gethash p *package-i18n-catalogs*))))

  (defun validate-i18n-key (key &key catalog (package *package*))
    "Compile-time validate message KEY against CATALOG (or PACKAGE's registered catalog).
Returns the canonical lowercase key string or signals `mandrill-i18n-compile-error`."
    (values (validate-i18n-call key nil :catalog catalog :package package :check-params nil)))

  (defun validate-i18n-call (key arg-plist &key catalog (package *package*) (check-params t))
    "Compile-time validate message KEY and ARG-PLIST against CATALOG (or PACKAGE's catalog).
Returns `(values canonical-key validated-arg-pairs)` or signals `mandrill-i18n-compile-error`."
    (let* ((cat-name (or catalog (find-package-i18n-catalog package)))
           (spec (and cat-name (find-i18n-catalog cat-name))))
      (unless spec
        (%i18n-compile-error cat-name key
                             "No compile-time i18n catalog registered for package ~S (declare def-i18n-catalog first or pass :catalog)"
                             (if (packagep package) (package-name package) package)))
      (let* ((canonical-key (%normalize-message-key key cat-name))
             (contract (find canonical-key (i18n-catalog-spec-contracts spec)
                             :key #'i18n-message-contract-key :test #'string=)))
        (unless contract
          (%i18n-compile-error cat-name key
                               "Unknown message key ~S (normalized ~S) in catalog ~S"
                               key canonical-key cat-name))
        (unless check-params
          (return-from validate-i18n-call (values canonical-key nil)))
        (unless (evenp (length arg-plist))
          (%i18n-compile-error cat-name canonical-key
                               "Argument plist for message key ~S must have even length, got ~S"
                               canonical-key arg-plist))
        (let* ((declared-params (i18n-message-contract-params contract))
               (supplied (make-hash-table :test 'equal))
               (pairs
                 (loop for (arg-k arg-v) on arg-plist by #'cddr
                       for pname = (%normalize-param-name arg-k cat-name canonical-key)
                       for param-entry = (assoc pname declared-params :test #'string=)
                       do (unless param-entry
                            (%i18n-compile-error
                             cat-name canonical-key
                             "Unknown/extra argument ~S (~S) for message key ~S (declared params: ~S)"
                             arg-k pname canonical-key (mapcar #'car declared-params)))
                          (when (nth-value 1 (gethash pname supplied))
                            (%i18n-compile-error cat-name canonical-key
                                                 "Duplicate argument ~S for message key ~S" arg-k canonical-key))
                          (%check-literal-arg-type (cdr param-entry) arg-v cat-name canonical-key pname)
                          (setf (gethash pname supplied) arg-v)
                       collect (cons pname arg-v)))
               (missing (loop for (pname . nil) in declared-params
                              unless (nth-value 1 (gethash pname supplied))
                                collect pname)))
          (when missing
            (%i18n-compile-error cat-name canonical-key
                                 "Missing required argument(s) ~S for message key ~S in catalog ~S"
                                 missing canonical-key cat-name))
          (values canonical-key pairs)))))

  (defun i18n-catalog-entries (catalog-or-name)
    (let ((spec (if (i18n-catalog-spec-p catalog-or-name)
                    catalog-or-name
                    (find-i18n-catalog catalog-or-name))))
      (unless spec
        (%i18n-compile-error catalog-or-name nil "Unknown i18n catalog ~S" catalog-or-name))
      (loop for contract in (i18n-catalog-spec-contracts spec)
            for key = (i18n-message-contract-key contract)
            nconc (loop for (loc . msg) in (i18n-message-contract-messages contract)
                        collect (list loc key msg)))))

  ;; Validation helpers (backed by Rust `libmandrill_comptime_v1` `CultureId`) -

  (defun %ascii-alnum-p (ch)
    (let ((code (char-code ch)))
      (or (<= 97 code 122) (<= 65 code 90) (<= 48 code 57))))

  (defun %ascii-ident-char-p (ch) (or (%ascii-alnum-p ch) (char= ch #\_)))

  (defun canonicalize-bcp47-keyword (kw &key catalog-name key-str)
    "Canonicalize a CL keyword or string (e.g. `:en-US`, `:fr-FR`, `:zh-Hant-TW`, `:es-419`)
     strictly via Rust `mandrill-ffi:comptime-canonicalize-bcp47` (`CultureId` + RFC 5646 §2.1.1)."
    (let ((raw (cond
                 ((stringp kw) kw)
                 ((keywordp kw) (symbol-name kw))
                 (t (%i18n-compile-error catalog-name key-str
                                         "Invalid BCP-47 locale tag ~S~@[ for message key ~S~]"
                                         kw key-str)))))
      (multiple-value-bind (canon st diag)
          (mandrill-ffi:comptime-canonicalize-bcp47 raw)
        (unless (= st mandrill-ffi:+comptime-ok+)
          (%i18n-compile-error catalog-name key-str
                               "Invalid BCP-47 locale tag ~S~@[ for message key ~S~]: ~A"
                               kw key-str diag))
        canon)))

  (defun %canonical-bcp47-from-keyword (kw)
    (canonicalize-bcp47-keyword kw))

  (defun %normalize-locale-tag (raw catalog-name key-str)
    (canonicalize-bcp47-keyword raw :catalog-name catalog-name :key-str key-str))

  (defun %normalize-message-key (designator catalog-name)
    (when (and (consp designator) (eq (first designator) 'quote) (= (length designator) 2))
      (return-from %normalize-message-key (%normalize-message-key (second designator) catalog-name)))
    (let ((raw (cond
                 ((stringp designator) designator)
                 ((and (symbolp designator) (not (null designator)))
                  (string-downcase (symbol-name designator)))
                 (t (%i18n-compile-error catalog-name designator
                                         "Message key must be a keyword, symbol, or string literal, got ~S"
                                         designator)))))
      (when (or (zerop (length raw)) (find #\Nul raw))
        (%i18n-compile-error catalog-name designator
                             "Message key must be non-empty and contain no NUL bytes: ~S" designator))
      raw))

  (defun %normalize-param-name (designator catalog-name key-str)
    (let ((raw (cond
                 ((stringp designator) designator)
                 ((and (symbolp designator) (not (null designator)))
                  (substitute #\_ #\- (string-downcase (symbol-name designator))))
                 (t (%i18n-compile-error catalog-name key-str
                                         "Parameter name must be a symbol, keyword, or string, got ~S"
                                         designator)))))
      (when (or (zerop (length raw)) (not (every #'%ascii-ident-char-p raw)))
        (%i18n-compile-error catalog-name key-str
                             "Parameter name ~S (~S) must match [A-Za-z0-9_]+" designator raw))
      raw))

  (defun %normalize-param-type (type-spec catalog-name key-str param-name)
    "Validate ONE canonical i18n parameter type (`:any`, `:string`, `:i64`, `:bool`)."
    (case type-spec
      (:any    :any)
      (:string :string)
      (:i64    :i64)
      (:bool   :bool)
      (otherwise
       (%i18n-compile-error
        catalog-name key-str
        "Unsupported parameter type ~S for parameter ~S (expected :any, :string, :i64, or :bool)"
        type-spec param-name))))

  (defun %parse-param-specs (raw-params catalog-name key-str)
    (unless (listp raw-params)
      (%i18n-compile-error catalog-name key-str
                           ":params must be a list of parameter names or (name type) pairs, got ~S"
                           raw-params))
    (let ((seen (make-hash-table :test 'equal)))
      (loop for item in raw-params
            collect (multiple-value-bind (pname ptype)
                        (if (consp item)
                            (progn
                              (unless (= (length item) 2)
                                (%i18n-compile-error catalog-name key-str
                                                     "Typed parameter entry must be (name type), got ~S" item))
                              (let ((n (%normalize-param-name (first item) catalog-name key-str)))
                                (values n (%normalize-param-type (second item) catalog-name key-str n))))
                            (values (%normalize-param-name item catalog-name key-str) :any))
                      (when (gethash pname seen)
                        (%i18n-compile-error catalog-name key-str
                                             "Duplicate parameter ~S in :params for message key ~S"
                                             pname key-str))
                      (setf (gethash pname seen) t)
                      (cons pname ptype)))))

  (defun %extract-template-placeholders (template catalog-name key-str locale)
    (unless (stringp template)
      (%i18n-compile-error catalog-name key-str
                           "Message template for locale ~S must be a string, got ~S" locale template))
    (when (find #\Nul template)
      (%i18n-compile-error catalog-name key-str
                           "Message template for locale ~S contains forbidden NUL byte" locale))
    (let ((len (length template))
          (i 0)
          (fields nil))
      (loop while (< i len)
            for ch = (char template i)
            for next = (and (< (1+ i) len) (char template (1+ i)))
            do (cond
                 ((and (char= ch #\{) (eql next #\{)) (incf i 2))
                 ((char= ch #\{)
                  (let ((close-pos (position #\} template :start (1+ i))))
                    (unless close-pos
                      (%i18n-compile-error catalog-name key-str
                                           "Unmatched '{' in template for locale ~S: ~S" locale template))
                    (let ((field (subseq template (1+ i) close-pos)))
                      (when (or (zerop (length field)) (not (every #'%ascii-ident-char-p field)))
                        (%i18n-compile-error catalog-name key-str
                                             "Invalid placeholder {~A} in template for locale ~S: ~S"
                                             field locale template))
                      (pushnew field fields :test #'string=)
                      (setf i (1+ close-pos)))))
                 ((and (char= ch #\}) (eql next #\})) (incf i 2))
                 ((char= ch #\})
                  (%i18n-compile-error catalog-name key-str
                                       "Unmatched '}' in template for locale ~S: ~S" locale template))
                 (t (incf i))))
      (nreverse fields)))

  (defun %build-message-contract (catalog-name key-str raw-params raw-messages default-locale)
    (unless (consp raw-messages)
      (%i18n-compile-error catalog-name key-str
                           "Message key ~S must provide at least one locale translation" key-str))
    (let* ((explicit-params (%parse-param-specs raw-params catalog-name key-str))
           (seen-locales (make-hash-table :test 'equalp))
           (has-default nil)
           (default-phs nil)
           (parsed-entries
             (loop for entry in raw-messages
                   do (unless (and (consp entry) (= (length entry) 2))
                        (%i18n-compile-error catalog-name key-str
                                             "Each :messages item for ~S must be (locale template), got ~S"
                                             key-str entry))
                   collect (destructuring-bind (raw-loc tpl) entry
                             (let ((loc (%normalize-locale-tag raw-loc catalog-name key-str)))
                               (when (gethash loc seen-locales)
                                 (%i18n-compile-error catalog-name key-str
                                                      "Duplicate locale ~S for message key ~S" loc key-str))
                               (setf (gethash loc seen-locales) t)
                               (let ((phs (%extract-template-placeholders tpl catalog-name key-str loc)))
                                 (when (string-equal loc default-locale)
                                   (setf has-default t
                                         default-phs phs))
                                 (list loc tpl phs)))))))
      (unless has-default
        (%i18n-compile-error catalog-name key-str
                             "Message key ~S is missing required translation for default locale ~S"
                             key-str default-locale))
      ;; Verify any optional explicit `:params` entries correspond to real `{placeholder}`s
      ;; in the default locale template (auto-inferred Single Source of Truth).
      (dolist (ep explicit-params)
        (unless (member (car ep) default-phs :test #'string=)
          (%i18n-compile-error
           catalog-name key-str
           "Explicit :params declares {~A} for key ~S, which does not appear in default locale ~S template (found: ~S)"
           (car ep) key-str default-locale default-phs)))
      ;; Cross-check every non-default locale uses only placeholders from the default locale contract.
      (dolist (pe parsed-entries)
        (destructuring-bind (loc _tpl phs) pe
          (declare (ignore _tpl))
          (unless (string-equal loc default-locale)
            (dolist (ph phs)
              (unless (member ph default-phs :test #'string=)
                (%i18n-compile-error
                 catalog-name key-str
                 "Template for key ~S locale ~S uses placeholder {~A} not present in default locale ~S (contract placeholders: ~S)"
                 key-str loc ph default-locale default-phs))))))
      (let ((final-params
              (loop for ph in default-phs
                    for override = (assoc ph explicit-params :test #'string=)
                    collect (cons ph (if override (cdr override) :any))))
            (messages (mapcar (lambda (pe) (cons (first pe) (second pe))) parsed-entries)))
        (make-i18n-message-contract :key key-str :params final-params :messages messages))))

  (defun %parse-key-clause (clause catalog-name default-locale)
    "Parse ONE canonical flat Clojure-style entry `(:msg-key [:params (...)] :en-US \"...\" ...)`."
    (unless (and (consp clause) (>= (length clause) 3))
      (%i18n-compile-error
       catalog-name nil
       "Invalid catalog entry ~S; expected `(:msg-key [:params (...)] :en-US \"...\" ...)`"
       clause))
    (let* ((key-str (%normalize-message-key (first clause) catalog-name))
           (rest-plist (cdr clause))
           (raw-params nil)
           (saw-params nil)
           (raw-messages nil))
      (unless (and (consp rest-plist) (evenp (length rest-plist)))
        (%i18n-compile-error catalog-name key-str
                             "Malformed options/locales in i18n entry for ~S: ~S" key-str rest-plist))
      (loop for (k v) on rest-plist by #'cddr do
        (cond
          ((eq k :params)
           (when saw-params
             (%i18n-compile-error catalog-name key-str
                                  "Duplicate :params clause in i18n entry for ~S" key-str))
           (setf raw-params v saw-params t))
          (t
           (push (list k v) raw-messages))))
      (%build-message-contract catalog-name key-str raw-params (nreverse raw-messages) default-locale)))

  (defun %serialize-contract (c)
    (list (i18n-message-contract-key c)
          (i18n-message-contract-params c)
          (i18n-message-contract-messages c)))

  (defun %register-i18n-catalog! (name default-locale serialized-contracts &optional dir)
    (let ((spec (make-i18n-catalog-spec
                 :name name :default-locale default-locale :dir dir
                 :contracts (loop for (k p m) in serialized-contracts
                                  collect (make-i18n-message-contract :key k :params p :messages m)))))
      (setf (gethash name *i18n-catalogs*) spec)
      (when (symbol-package name)
        (setf (gethash (symbol-package name) *package-i18n-catalogs*) name))
      spec))

  (defun %emit-i18n-catalog-registration (name default-locale serialized dir export-opt)
    (effect-internal:maybe-wrap-export
     export-opt (list name)
     `(eval-when (:compile-toplevel :load-toplevel :execute)
        (%register-i18n-catalog! ',name ,default-locale ',serialized ,dir)
        (defparameter ,name (find-i18n-catalog ',name)))))

  ;; File-backed JSON locale directory compile-time loader (via Rust `serde_json`) --

  (defun %read-utf8-file (path catalog-name)
    (handler-case
        (with-open-file (in path :direction :input :external-format :utf-8)
          (let ((buf (make-array 0 :element-type 'character :adjustable t :fill-pointer 0)))
            (loop for ch = (read-char in nil nil)
                  while ch do (vector-push-extend ch buf))
            (coerce buf 'simple-string)))
      (error (c)
        (%i18n-compile-error catalog-name nil "Failed to read locale file ~A: ~A" path c))))

  (defun %flatten-i18n-json-ast (ast prefix catalog-name locale out)
    (unless (and (consp ast) (eq (car ast) :object))
      (%i18n-compile-error catalog-name nil
                           "Locale file ~S JSON root/subtree must be an object, got ~S"
                           locale (if (consp ast) (car ast) ast)))
    (dolist (pair (cdr ast) out)
      (let* ((k (car pair))
             (v (cdr pair)))
        (when (or (not (stringp k)) (zerop (length k)) (find #\Nul k))
          (%i18n-compile-error catalog-name k
                               "Invalid JSON key ~S in locale ~S" k locale))
        (let ((full-key (if (zerop (length prefix)) k (concatenate 'string prefix "." k))))
          (cond
            ((and (consp v) (eq (car v) :string))
             (push (cons full-key (cdr v)) out))
            ((and (consp v) (eq (car v) :object))
             (setf out (%flatten-i18n-json-ast v full-key catalog-name locale out)))
            (t
             (%i18n-compile-error catalog-name full-key
                                  "Locale ~S key ~S must map to a JSON string or nested object, got ~S"
                                  locale full-key (if (consp v) (car v) v))))))))

  (defun %load-i18n-dir-contracts (catalog-name default-locale dir-str params-clauses)
    (mandrill-ffi:ensure-comptime-library-loaded)
    (let* ((dir-slash (if (and (plusp (length dir-str))
                               (char= (char dir-str (1- (length dir-str))) #\/))
                          dir-str
                          (concatenate 'string dir-str "/")))
           (files (sort (directory (merge-pathnames (make-pathname :name :wild :type "json")
                                                    (pathname dir-slash)))
                        #'string< :key #'namestring))
           (seen-locales (make-hash-table :test 'equalp))
           (by-key (make-hash-table :test 'equal))
           (key-order nil)
           (param-map (make-hash-table :test 'equal)))
      (when (null files)
        (%i18n-compile-error catalog-name nil
                             "i18n :dir ~S contains no `<locale>.json` files" dir-str))
      (dolist (entry params-clauses)
        (unless (and (consp entry) (>= (length entry) 2))
          (%i18n-compile-error catalog-name nil
                               "Each :params entry must be `(key (param type) ...)`, got ~S" entry))
        (let ((k (%normalize-message-key (first entry) catalog-name)))
          (when (nth-value 1 (gethash k param-map))
            (%i18n-compile-error catalog-name k "Duplicate :params declaration for key ~S" k))
          (setf (gethash k param-map) (rest entry))))
      (dolist (path files)
        (let ((locale (canonicalize-bcp47-keyword (pathname-name path) :catalog-name catalog-name)))
          (when (gethash locale seen-locales)
            (%i18n-compile-error catalog-name nil "Duplicate locale file ~S in ~A" locale dir-str))
          (setf (gethash locale seen-locales) t)
          (let* ((json-str (%read-utf8-file path catalog-name))
                 (parsed (effect-internal:parse-json-to-ast-comptime json-str +serde-json-recursion-limit+)))
            (unless (and (consp parsed) (eq (car parsed) :ok))
              (%i18n-compile-error catalog-name nil
                                   "Invalid JSON in locale file ~A: ~A" path (cdr parsed)))
            (let ((entries (nreverse (%flatten-i18n-json-ast (cdr parsed) "" catalog-name locale nil))))
              (when (null entries)
                (%i18n-compile-error catalog-name nil "Locale file ~A contains no message entries" path))
              (dolist (kv entries)
                (let ((k (car kv)) (tpl (cdr kv)))
                  (unless (nth-value 1 (gethash k by-key))
                    (push k key-order))
                  (push (list locale tpl) (gethash k by-key))))))))
      (maphash (lambda (pk _pv)
                 (declare (ignore _pv))
                 (unless (nth-value 1 (gethash pk by-key))
                   (%i18n-compile-error catalog-name pk
                                        ":params declared for unknown key ~S (not found in ~A)" pk dir-str)))
               param-map)
      (loop for k in (nreverse key-order)
            collect (%build-message-contract catalog-name k
                                             (gethash k param-map)
                                             (nreverse (gethash k by-key))
                                             default-locale))))

  (defun %check-literal-arg-type (expected-type val-expr catalog-name key-str param-name)
    (let ((mismatch-p
            (ecase expected-type
              (:any    nil)
              (:string (or (integerp val-expr) (floatp val-expr) (eq val-expr t) (eq val-expr nil)))
              (:i64    (or (stringp val-expr) (eq val-expr t) (eq val-expr nil)))
              (:bool   (or (stringp val-expr) (integerp val-expr) (floatp val-expr))))))
      (when mismatch-p
        (%i18n-compile-error catalog-name key-str
                             "Argument type mismatch for parameter ~S of key ~S: expected ~S, got literal ~S"
                             param-name key-str expected-type val-expr)))))

(defmacro def-i18n-catalog (name &body body)
  "Declare and compile-time validate a typed `MessageContract` i18n catalog at NAME.
   `{placeholder}` arguments are automatically inferred from the `:default` locale templates
   and cross-checked across all locales at macroexpansion time (`:params` is strictly optional
   only when narrowing specific placeholders to `:i64`, `:string`, or `:bool`).
   ONE canonical syntax:
     (def-i18n-catalog *cafe-i18n*
       :default :en-US :dir \"locales/\" :system :full-stack-cafe)
     ;; or inline flat entries:
     (def-i18n-catalog *app-i18n*
       :default :en-US
       (:nav-menu :en-US \"Menu\" :fr \"Carte\")
       (:welcome  :en-US \"Welcome {name} ({count})\" :fr \"Bienvenue {name} ({count})\"))"
  (unless (and (symbolp name) (not (keywordp name)))
    (%i18n-compile-error name nil "def-i18n-catalog name must be a non-keyword symbol, got ~S" name))
  (let ((rest body)
        (raw-default nil)
        (dir-spec nil)
        (sys-spec nil)
        (params-spec nil)
        (export-opt :auto))
    (loop while (and rest (keywordp (first rest))) do
      (when (null (cdr rest))
        (%i18n-compile-error name nil "Option ~S in def-i18n-catalog ~S is missing its value" (first rest) name))
      (let ((k (pop rest)) (v (pop rest)))
        (case k
          (:default (setf raw-default v))
          (:dir     (setf dir-spec v))
          (:system  (setf sys-spec v))
          (:params  (setf params-spec v))
          (:export  (setf export-opt v))
          (otherwise (%i18n-compile-error name nil
                                          "Unknown option ~S in def-i18n-catalog ~S (allowed: :default :dir :system :params :export)"
                                          k name)))))
    (unless raw-default
      (%i18n-compile-error name nil "def-i18n-catalog ~S requires :default" name))
    (let ((default-locale (%normalize-locale-tag raw-default name nil)))
      (if dir-spec
          (progn
            (when rest
              (%i18n-compile-error name nil
                                   "def-i18n-catalog ~S with :dir does not accept inline message entries: ~S"
                                   name rest))
            (let* ((resolved-dir (if sys-spec
                                     (resolve-system-subpath sys-spec dir-spec)
                                     (%coerce-comptime-string dir-spec "i18n-dir")))
                   (contracts (%load-i18n-dir-contracts name default-locale resolved-dir params-spec))
                   (serialized (mapcar #'%serialize-contract contracts)))
              (%register-i18n-catalog! name default-locale serialized resolved-dir)
              (%emit-i18n-catalog-registration name default-locale serialized resolved-dir export-opt)))
          (progn
            (when (null rest)
              (%i18n-compile-error name nil "def-i18n-catalog ~S requires :dir or at least one message entry" name))
            (let* ((seen-keys (make-hash-table :test 'equal))
                   (contracts
                     (loop for clause in rest
                           for contract = (%parse-key-clause clause name default-locale)
                           for key-str = (i18n-message-contract-key contract)
                           do (when (gethash key-str seen-keys)
                                (%i18n-compile-error name key-str "Duplicate message key ~S in catalog ~S" key-str name))
                              (setf (gethash key-str seen-keys) t)
                           collect contract))
                   (serialized (mapcar #'%serialize-contract contracts)))
              (%register-i18n-catalog! name default-locale serialized nil)
              (%emit-i18n-catalog-registration name default-locale serialized nil export-opt)))))))

(defmacro i18n-check-message (catalog key &rest arg-plist)
  "Validate message KEY and ARG-PLIST against compile-time `MessageContract` CATALOG."
  (unless (symbolp catalog)
    (%i18n-compile-error catalog key
                         "i18n-check-message catalog must be a symbol defined by def-i18n-catalog, got ~S"
                         catalog))
  (multiple-value-bind (canonical-key pairs)
      (validate-i18n-call key arg-plist :catalog catalog)
    (let ((bindings (mapcar (lambda (p) `(cons ,(car p) ,(cdr p))) pairs)))
      `(make-bound-message
        :catalog-name ',catalog
        :key ,canonical-key
        :args ,(if bindings `(list ,@bindings) 'nil)))))
