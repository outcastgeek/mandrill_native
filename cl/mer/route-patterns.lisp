;;;; cl/mer/route-patterns.lisp
;;;;
;;;; Compile-time MER conditions, canonical name/method/prefix helpers,
;;;; Rust-backed route pattern parser & conflict normalizer
;;;; (`ffi:comptime-parse-route-pattern`), `*mer-route-schemas*`, and
;;;; compile-time-checked reverse URL macros (`mer:checked-route-url`,
;;;; `mer:checked-route-path`, `mer:url-path`, `mer:url-for`) (Negative Proof #16).

(cl:in-package #:mer-internal)

;; Compile-Time Conditions ---------------------------------------------------

  (define-condition mer:mandrill-mer-config-error (effect-internal:mandrill-compile-error)
    ()
    (:report (lambda (c stream)
               (format stream "MER compile-time Configurator error: ~A"
                       (effect-internal:mandrill-compile-error-diagnostic c)))))

  (define-condition mandrill-mer-config-error (mer:mandrill-mer-config-error) ())

  (defun mer:mer-config-error-diagnostic (condition)
    (effect-internal:mandrill-compile-error-diagnostic condition))

  (defun mer-config-error-diagnostic (condition)
    (effect-internal:mandrill-compile-error-diagnostic condition))

  (define-condition mer:mandrill-mer-url-compile-error (effect-internal:mandrill-compile-error)
    ()
    (:report (lambda (c stream)
               (format stream "MER compile-time reverse URL error: ~A"
                       (effect-internal:mandrill-compile-error-diagnostic c)))))

  (define-condition mandrill-mer-url-compile-error (mer:mandrill-mer-url-compile-error) ())

  (defun mer:mer-url-error-diagnostic (condition)
    (effect-internal:mandrill-compile-error-diagnostic condition))

  (defun mer-url-error-diagnostic (condition)
    (effect-internal:mandrill-compile-error-diagnostic condition))

  (defun %config-error (fmt &rest args)
    (error 'mandrill-mer-config-error :diagnostic (apply #'format nil fmt args)))

  (defun %url-compile-error (fmt &rest args)
    (error 'mandrill-mer-url-compile-error :diagnostic (apply #'format nil fmt args)))

  ;; Canonical Name, Method, & Rust-Validated Prefix/Pattern Helpers -----------

  (defun %unwrap-quote (form)
    (if (and (consp form) (eq (first form) 'quote) (consp (cdr form)) (null (cddr form)))
        (second form)
        form))

  (defun %canonical-simple-name (designator label)
    (let ((val (%unwrap-quote designator)))
      (cond
        ((stringp val)
         (when (zerop (length val)) (%config-error "~A name must not be empty" label))
         (string-downcase val))
        ((and (symbolp val) (not (null val)))
         (string-downcase (symbol-name val)))
        (t
         (%config-error "~A name must be a symbol, keyword, or string, got ~S" label designator)))))

  (defun %canonical-param-key (designator label)
    "Normalize route capture key (`:order-id` -> `\"order_id\"`, `\"order_id\"` -> `\"order_id\"`)."
    (substitute #\_ #\- (%canonical-simple-name designator label)))

  (defun %canonical-method (method-designator)
    (if (null method-designator)
        "*"
        (let ((val (%unwrap-quote method-designator)))
          (string-upcase
           (cond
             ((stringp val) (if (zerop (length val)) "*" val))
             ((symbolp val)
              (let ((s (string-upcase (symbol-name val))))
                (cond
                  ((or (string= s "ANY") (string= s "METHODANY") (string= s "*")) "*")
                  ((and (> (length s) 6) (string= (subseq s 0 6) "METHOD")) (subseq s 6))
                  (t s))))
             (t (%config-error "Route :method must be a string, keyword, or symbol, got ~S"
                               method-designator)))))))

  (defun %parse-route-pattern-via-rust (prefix pattern)
    "Validate and parse PREFIX + PATTERN strictly via Rust `ffi:comptime-parse-route-pattern`.
     Returns `(values full-pattern normalized-signature params-list comptime-flags)`."
    (unless (and (stringp pattern) (plusp (length pattern)))
      (%config-error "Route pattern must be a non-empty string, got ~S" pattern))
    (let* ((pfx (or prefix ""))
           (clean-pfx (cond
                        ((string= pfx "/") "")
                        ((and (> (length pfx) 0) (char= (char pfx (1- (length pfx))) #\/))
                         (subseq pfx 0 (1- (length pfx))))
                        (t pfx)))
           (full-pat (cond
                       ((zerop (length clean-pfx)) pattern)
                       ((string= pattern "/") clean-pfx)
                       (t (concatenate 'string clean-pfx pattern)))))
      (handler-case
          (multiple-value-bind (sig params flags)
              (effect-server-internal:comptime-parse-route-pattern pfx pattern)
            (values full-pat sig (mapcar #'string-downcase params) flags))
        (effect-internal:mandrill-compile-error (c)
          (%config-error "~A" (effect-internal:mandrill-compile-error-diagnostic c))))))

  (defun %join-route-prefix (prefix pattern)
    "Join PREFIX + PATTERN validating strictly via Rust `ffi:comptime-parse-route-pattern`."
    (nth-value 0 (%parse-route-pattern-via-rust prefix pattern)))

  ;; Route Pattern Parser, Normalizer, & Schema Registry -----------------------

  (eval-when (:compile-toplevel :load-toplevel :execute)
    (defvar *mer-route-schemas* (make-hash-table :test 'equal)
      "Compile-time registry mapping lowercase route names to required capture param lists.")

    (defvar *mer-route-pregenerators* (make-hash-table :test 'equal)
      "Compile-time set of lowercase route names declaring a route-attached `:pregenerator`.")

    (defparameter *url-option-keys*
      '("_query" "_anchor" "_scheme" "_host" "_port" "_pregenerator"))
    (defvar *mer-route-patterns* (make-hash-table :test 'equal)))

  (defun parse-route-pattern-params (pattern)
    "Extract ordered required capture parameter names from PATTERN via Rust `comptime-parse-route-pattern`."
    (nth-value 2 (%parse-route-pattern-via-rust "" pattern)))

  (defun normalize-route-pattern-signature (pattern)
    "Normalize PATTERN for conflict detection strictly via Rust `comptime-parse-route-pattern`."
    (nth-value 1 (%parse-route-pattern-via-rust "" pattern)))

  (defun register-route-schema (route-name pattern &optional params has-pregenerator)
    (let* ((key (%canonical-simple-name route-name "Route"))
           (resolved (if params
                         (mapcar (lambda (p) (%canonical-param-key p "Route param")) params)
                         (mapcar (lambda (p) (%canonical-param-key p "Route param"))
                                 (parse-route-pattern-params pattern)))))
      (setf (gethash key *mer-route-schemas*) resolved
            (gethash key *mer-route-patterns*) pattern)
      (if has-pregenerator
          (setf (gethash key *mer-route-pregenerators*) t)
          (remhash key *mer-route-pregenerators*))
      resolved))

  (defun lookup-route-schema (route-name)
    (gethash (%canonical-simple-name route-name "Route") *mer-route-schemas*))

  (defun lookup-route-pattern (route-name)
    (gethash (%canonical-simple-name route-name "Route") *mer-route-patterns*))

  (defun route-has-pregenerator-p (route-name)
    (not (null (gethash (%canonical-simple-name route-name "Route") *mer-route-pregenerators*))))

(defmacro mer:route-pattern (route-name)
  "Compile-time-verified static path pattern string for registered route ROUTE-NAME."
  (let ((rname (%canonical-simple-name route-name "Route")))
    (multiple-value-bind (pat found-p) (lookup-route-pattern rname)
      (unless found-p
        (%url-compile-error "Unknown route ~S in mer:route-pattern (not registered in def-app)" route-name))
      pat)))

  (defun %coerce-route-param-expr (val)
    "Coerce capture parameter value: literal string/keyword/integer folds at compile time;
     dynamic Coalton values coerce via `html:i18n-arg-str` (`String`, integers, `Boolean`,
     every `def-id`, and every `def-enum`)."
    (cond
      ((stringp val)  val)
      ((keywordp val) (string-downcase (symbol-name val)))
      ((integerp val) (princ-to-string val))
      (t              `(effect-html:i18n-arg-str ,val))))

  (defun %build-coalton-param-list (pairs)
    (if (null pairs)
        'coalton:Nil
        `(coalton:Cons (coalton-prelude:Tuple ,(caar pairs) ,(%coerce-route-param-expr (cdar pairs)))
                       ,(%build-coalton-param-list (rest pairs)))))

;;; Compile-Time-Checked Reverse URL Macros (Negative Proof #16) --------------

(defun %expand-checked-route (macro-name req route-name param-plist kind error-domain)
  "Validate ROUTE-NAME and every `{capture}` parameter at compile time against `*mer-route-schemas*`
   (normalizing `-` -> `_` on capture keys and coercing values via `html:i18n-arg-str`)
   and emit a Rust-backed `route-path` or `route-url` call in ERROR-DOMAIN (`:server`, `:mer`, `:html`)."
  (let ((rname (%canonical-simple-name route-name "Route")))
    (multiple-value-bind (required-params found-p)
        (lookup-route-schema rname)
      (unless found-p
        (%url-compile-error "Unknown route ~S in ~A (not registered in *mer-route-schemas*)"
                            route-name macro-name))
      (unless (evenp (length param-plist))
        (%url-compile-error "~A for route ~S requires even key/value parameter plist, got ~S"
                            macro-name rname param-plist))
      (let ((supplied (make-hash-table :test 'equal))
            (capture-pairs nil)
            (opt-query nil) (opt-anchor nil) (opt-scheme nil) (opt-host nil) (opt-port nil)
            (opt-pregen nil)
            (has-opts nil))
        (loop for (k v) on param-plist by #'cddr do
          (let* ((raw-kname (%canonical-simple-name k (format nil "~A parameter" macro-name)))
                 (kname     (substitute #\_ #\- raw-kname)))
            (cond
              ((or (member kname *url-option-keys* :test #'string=)
                   (and (string= kname "pregenerator")
                        (not (member "pregenerator" required-params :test #'string=))))
               (setf has-opts t)
               (cond
                 ((string= kname "_query")        (setf opt-query (mer::%url-opt-compile-query v)))
                 ((string= kname "_anchor")       (setf opt-anchor v))
                 ((string= kname "_scheme")       (setf opt-scheme v))
                 ((string= kname "_host")         (setf opt-host v))
                 ((string= kname "_port")         (setf opt-port v))
                 ((or (string= kname "_pregenerator") (string= kname "pregenerator"))
                  (setf opt-pregen v))))
              ((not (member kname required-params :test #'string=))
               (%url-compile-error
                "Unknown capture parameter ~S for route ~S (expected parameters: ~:[none~;~:*~{~A~^, ~}~])"
                k rname required-params))
              ((gethash kname supplied)
               (%url-compile-error "Duplicate capture parameter ~S for route ~S" k rname))
              (t
               (setf (gethash kname supplied) t)
               (push (cons kname v) capture-pairs)))))
        (unless (or opt-pregen (route-has-pregenerator-p rname))
          (let ((missing (loop for p in required-params unless (gethash p supplied) collect p)))
            (when missing
              (%url-compile-error "Missing required capture parameter(s) ~{~A~^, ~} for route ~S"
                                  missing rname))))
        (let ((params-form (%build-coalton-param-list (nreverse capture-pairs)))
              (pregen-form (cond
                             ((null opt-pregen) 'coalton-prelude:None)
                             ((or (eq opt-pregen 'coalton-prelude:None)
                                  (and (consp opt-pregen) (eq (first opt-pregen) 'coalton-prelude:Some)))
                              opt-pregen)
                             (t `(coalton-prelude:Some ,opt-pregen)))))
          (ecase kind
            (:path
             (let ((fn-sym (ecase error-domain
                             (:server 'mer:route-path)
                             (:mer    'mer::%route-path-mer)
                             (:html   'mer::%route-path-html))))
               `(,fn-sym ,req ,rname ,params-form)))
            (:url
             (if has-opts
                 (let ((fn-sym (ecase error-domain
                                 (:server 'mer:route-url-with-options)
                                 (:mer    'mer::%route-url-with-options-mer)
                                 (:html   'mer::%route-url-with-options-html))))
                   `(,fn-sym
                     ,req ,rname ,params-form ,pregen-form
                     (mer::%make-url-options
                      ,(or opt-query 'coalton:Nil)
                      ,(if opt-anchor `(coalton-prelude:Some ,opt-anchor) 'coalton-prelude:None)
                      ,(if opt-scheme `(coalton-prelude:Some ,opt-scheme) 'coalton-prelude:None)
                      ,(if opt-host `(coalton-prelude:Some ,opt-host) 'coalton-prelude:None)
                      ,(if opt-port `(coalton-prelude:Some ,opt-port) 'coalton-prelude:None))))
                 (let ((fn-sym (ecase error-domain
                                 (:server 'mer:route-url)
                                 (:mer    'mer::%route-url-mer)
                                 (:html   'mer::%route-url-html))))
                   `(,fn-sym ,req ,rname ,params-form))))))))))

(defmacro mer:url-path (req route-name &rest param-plist)
  "Compile-time-checked reverse path (`Effect :r MerError String` in handlers, or direct `:href`/`:action` in `html-frag`)."
  (%expand-checked-route "url-path" req route-name param-plist :path :mer))

(defmacro mer:url-for (req route-name &rest param-plist)
  "Compile-time-checked full reverse URL (`Effect :r MerError String` in handlers, or direct `:href`/`:action` in `html-frag`)."
  (%expand-checked-route "url-for" req route-name param-plist :url :mer))

(defun %expand-html-checked-route-attr (kind)
  (lambda (sink-var attr-name form)
    (destructuring-bind (op req route-name &rest param-plist) form
      (let* ((url-var (gensym "REV-URL"))
             (eff-expr (%expand-checked-route (string-downcase (symbol-name op))
                                              req route-name param-plist kind :html))
             (writer (if (member attr-name '("href" "src" "action" "formaction" "poster" "cite")
                                 :test #'string-equal)
                         'effect-html:html-sink-url-attr
                         'effect-html:html-sink-attr)))
        `(effect:eff-flat-map
          ,eff-expr
          (coalton:fn (,url-var) (,writer ,sink-var ,attr-name ,url-var)))))))

(effect-html-internal:register-html-attr-effect-expander
 'mer:url-path (%expand-html-checked-route-attr :path))
(effect-html-internal:register-html-attr-effect-expander
 'mer:url-for (%expand-html-checked-route-attr :url))
