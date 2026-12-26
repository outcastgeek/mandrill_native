;;;; cl/effect_html/macros.lisp
;;;;
;;;; Compile-time HTML5 / SVG / `@ui-sdk/web` verification (backed by Rust
;;;; `libmandrill_comptime_v1` `mandrill-ffi:comptime-validate-html-ident`) and
;;;; hygienic template macros lowering strictly into Rust `crates/effect_html::HtmlSink`
;;;; via `effect-html:html-sink-*` (zero HTML string assembly, zero `raw-html`).

(in-package #:effect-html-internal)

(eval-when (:compile-toplevel :load-toplevel :execute)

  ;; Compile-time error condition (Negative Proof #17) -------------------------

  (define-condition mandrill-html-compile-error (mandrill-ffi:mandrill-compile-error)
    ()
    (:report (lambda (c stream)
               (format stream "Compile-time HTML / @ui-sdk/web verification failed: ~A"
                       (mandrill-ffi:mandrill-compile-error-diagnostic c)))))

  (defun html-error-diagnostic (condition)
    (mandrill-ffi:mandrill-compile-error-diagnostic condition))

  (defun html-compile-error (fmt &rest args)
    (error 'mandrill-html-compile-error :diagnostic (apply #'format nil fmt args)))

  ;; Authoritative HTML5 / `@ui-sdk/web` compile-time tables & registries ------

  (defvar *html-url-attrs*
    '("href" "src" "action" "formaction" "poster" "cite" "xlink:href"))

  (defun %string->byte-list (str)
    (when (stringp str)
      (loop for ch across str collect (char-code ch))))

  (defvar *html-boolean-attrs*
    '("disabled" "hidden" "required" "checked" "open" "selected"
      "novalidate" "readonly" "invalid" "default-open" "default-checked"
      "focusable-when-disabled" "data-agent-hidden"
      "defer" "async" "autofocus" "multiple" "controls" "loop"
      "muted" "playsinline" "inert"
      "shadowrootdelegatesfocus" "shadowrootclonable" "shadowrootserializable"))

  (defvar *forbidden-aria-widget-roles*
    '(("dialog"     . "@ui-sdk/web <ui-dialog>")
      ("listbox"    . "@ui-sdk/web <ui-select>")
      ("tablist"    . "@ui-sdk/web <ui-tabs>")
      ("menu"       . "@ui-sdk/web <ui-menu>")
      ("switch"     . "@ui-sdk/web <ui-switch>")
      ("slider"     . "@ui-sdk/web <ui-slider>")
      ("radiogroup" . "@ui-sdk/web <ui-radio-group>")
      ("toolbar"    . "@ui-sdk/web <ui-toolbar>")
      ("tree"       . "@ui-sdk/web <ui-tree>")))

  (defvar *html-capability-keywords*
    '((:runtime      . effect:HasRuntime)
      (:clock        . effect:HasClock)
      (:blocking     . effect:HasBlocking)
      (:cpu          . effect:HasCpu)
      (:cancellation . effect:HasCancellation)
      (:config       . effect:HasConfig)
      (:random       . effect:HasRandom)
      (:metrics      . effect:HasMetrics)
      (:http-client  . effect:HasHttpClient)
      (:tracing      . effect:HasTracing)
      (:otel         . effect:HasOtel)
      (:sql          . effect:HasSql)
      (:identity     . effect:HasIdentity)
      (:html         . effect:HasHtml)
      (:web          . effect:HasWeb)
      (:cms          . effect:HasCms)
      (:i18n         . effect:HasI18n)))

  (defvar *html-macro-expanders* (make-hash-table :test #'eq))
  (defvar *html-attr-effect-expanders* (make-hash-table :test #'eq))
  (defvar *defined-html-components* (make-hash-table :test #'eq))
  (defvar *html-layout-templates* (make-hash-table :test #'eq))

  (defvar *form-csrf-req-expander* nil
    "Optional compile-time hook `(lambda (&key sink-var req-expr method-expr action-expr field-expr attr-steps child-steps))`
     registered by higher layers (e.g., `cl/mer`) to expand `(:form :csrf-req req ...)` evaluating `:action` ONCE
     and minting a method+URI-bound CSRF token for that exact URL.")

  (defun register-html-expander (symbol expander-fn)
    (setf (gethash symbol *html-macro-expanders*) expander-fn)
    symbol)

  (defun register-html-attr-effect-expander (symbol expander-fn)
    "Register `(lambda (sink-var attr-name form) -> coalton-effect)` for effectful HTML attributes."
    (setf (gethash symbol *html-attr-effect-expanders*) expander-fn)
    symbol)

  (defun register-html-component (symbol)
    (setf (gethash symbol *defined-html-components*) t)
    symbol)

  (defun register-form-csrf-req-expander (expander-fn)
    "Register the compile-time expander hook for `(:form :csrf-req req ...)`."
    (setf *form-csrf-req-expander* expander-fn))

  ;; Authoritative Rust `libmandrill_comptime_v1` tag/attr/void validators -----

  (defun %ascii-lower-p (ch) (<= #.(char-code #\a) (char-code ch) #.(char-code #\z)))

  (defun %normalize-keyword-or-string (raw)
    (cond
      ((stringp raw) raw)
      ((keywordp raw)
       (let ((s (symbol-name raw)))
         (if (some #'%ascii-lower-p s) s (string-downcase s))))
      (t (html-compile-error "Expected static keyword or string name, got ~S" raw))))

  (defun validate-static-tag-name (raw-tag)
    "Validate RAW-TAG via ACL2 Domain 22 `mandrill-formal-kernels:html-sec-valid-ident-codes-p`
     and Rust `libmandrill_comptime_v1` (`effect_html::security`).
     Returns `(values tag-name is-void-p)`."
    (let ((tag (%normalize-keyword-or-string raw-tag)))
      (when (and (not (find #\: tag))
                 (not (mandrill-formal-kernels:html-sec-valid-ident-codes-p
                       (%string->byte-list tag))))
        (html-compile-error
         "Invalid static HTML tag name ~S (from ~S): rejected by ACL2 html-sec-valid-ident-codes-p"
         tag raw-tag))
      (multiple-value-bind (ok-p is-void-p diag)
          (mandrill-ffi:comptime-validate-html-ident :tag tag)
        (unless ok-p
          (html-compile-error
           "Invalid static HTML tag name ~S (from ~S): ~A"
           tag raw-tag (or diag "rejected by effect_html::security")))
        (values tag is-void-p))))

  (defun validate-static-attr-name (raw-attr)
    "Validate RAW-ATTR via ACL2 Domain 22 (`html-sec-event-handler-attr-p`,
     `html-sec-valid-ident-codes-p`) and Rust `libmandrill_comptime_v1` (`effect_html::security`),
     rejecting invalid syntax and forbidden inline `on*` event handlers."
    (let* ((attr (%normalize-keyword-or-string raw-attr))
           (codes (%string->byte-list attr)))
      (when (mandrill-formal-kernels:html-sec-event-handler-attr-p codes)
        (html-compile-error
         "Forbidden inline event-handler attribute ~S (from ~S): rejected by ACL2 html-sec-event-handler-attr-p"
         attr raw-attr))
      (when (and (not (find #\: attr))
                 (not (find #\. attr))
                 (not (mandrill-formal-kernels:html-sec-valid-ident-codes-p codes)))
        (html-compile-error
         "Invalid static HTML attribute name ~S (from ~S): rejected by ACL2 html-sec-valid-ident-codes-p"
         attr raw-attr))
      (multiple-value-bind (ok-p is-void-p diag)
          (mandrill-ffi:comptime-validate-html-ident :attr attr)
        (declare (ignore is-void-p))
        (unless ok-p
          (html-compile-error
           "Invalid static HTML attribute name ~S (from ~S): ~A"
           attr raw-attr (or diag "rejected by effect_html::security")))
        attr)))

  (defun html-url-attr-p (attr)
    (and (stringp attr)
         (not (null (mandrill-formal-kernels:html-sec-url-attr-p attr)))))
  (defun html-boolean-attr-p (attr) (not (null (member attr *html-boolean-attrs* :test #'string-equal))))

  (defun %split-ascii-whitespace (str)
    (let ((ws '(#\Space #\Tab #\Return #\Newline))
          (tokens nil) (len (length str)) (i 0))
      (loop while (< i len) do
        (loop while (and (< i len) (member (char str i) ws :test #'char=)) do (incf i))
        (let ((start i))
          (loop while (and (< i len) (not (member (char str i) ws :test #'char=))) do (incf i))
          (when (> i start) (push (subseq str start i) tokens))))
      (nreverse tokens)))

  (defun validate-role-attribute (tag-name attr-name raw-val)
    (when (string-equal attr-name "role")
      (let ((static-role
              (cond
                ((stringp raw-val) raw-val)
                ((keywordp raw-val) (string-downcase (symbol-name raw-val)))
                ((and (consp raw-val) (eq (car raw-val) 'quote)
                      (consp (cdr raw-val)) (null (cddr raw-val))
                      (or (stringp (cadr raw-val)) (symbolp (cadr raw-val))))
                 (if (stringp (cadr raw-val))
                     (cadr raw-val)
                     (string-downcase (symbol-name (cadr raw-val)))))
                (t nil))))
        (when static-role
          (dolist (token (%split-ascii-whitespace static-role))
            (let* ((lower (string-downcase token))
                   (entry (assoc lower *forbidden-aria-widget-roles* :test #'string=)))
              (when entry
                (html-compile-error
                 "Forbidden hand-rolled ARIA widget role=~S on <~A>: do not hand-roll widget ARIA roles; use ~A directly in Hiccup."
                 lower tag-name (cdr entry)))))))))

  ;; Static booleans & Coalton step sequencing ---------------------------------

  (defun %static-true-p (form)  (or (eq form t) (eq form 'coalton:True)))
  (defun %static-false-p (form) (or (null form) (eq form 'coalton:False)))

  (defun %static-attr-string (val-expr)
    "Fold static string, keyword (`:en` -> \"en\"), integer (`2` -> \"2\"), or boolean
     (`coalton:True`/`cl:t` -> \"true\", `coalton:False` -> \"false\") attribute values
     to compile-time strings; return NIL for dynamic Coalton expressions."
    (cond
      ((stringp val-expr)           val-expr)
      ((keywordp val-expr)          (%normalize-keyword-or-string val-expr))
      ((integerp val-expr)          (princ-to-string val-expr))
      ((%static-true-p val-expr)    "true")
      ((eq val-expr 'coalton:False) "false")
      (t                            nil)))

  (defun combine-html-steps (steps)
    (let ((clean (remove nil steps)))
      (cond
        ((null clean) '(effect:eff-unit))
        ((null (cdr clean)) (car clean))
        (t `(effect-html:html-then
             ,(car clean)
             (coalton:fn () ,(combine-html-steps (cdr clean))))))))

  ;; Attribute & element compilation -------------------------------------------

  (defun split-attrs-and-children (tag-name forms)
    (let ((attrs nil) (rest forms))
      (loop while (and (consp rest) (keywordp (car rest))) do
        (when (null (cdr rest))
          (html-compile-error "Attribute ~S on <~A> is missing its value expression" (car rest) tag-name))
        (let ((attr-name (validate-static-attr-name (car rest)))
              (val-expr (cadr rest)))
          (validate-role-attribute tag-name attr-name val-expr)
          (push (cons attr-name val-expr) attrs)
          (setf rest (cddr rest))))
      (values (nreverse attrs) rest)))

  (defun compile-attr-emission (sink-var attr-name val-expr)
    (cond
      ((and (consp val-expr) (symbolp (car val-expr))
            (gethash (car val-expr) *html-attr-effect-expanders*))
       (funcall (gethash (car val-expr) *html-attr-effect-expanders*)
                sink-var attr-name val-expr))
      ((html-boolean-attr-p attr-name)
       (cond
         ((%static-true-p val-expr)  `(effect-html:html-sink-bool-attr ,sink-var ,attr-name))
         ((%static-false-p val-expr) nil)
         (t `(coalton:if ,val-expr
                         (effect-html:html-sink-bool-attr ,sink-var ,attr-name)
                         (effect:eff-unit)))))
      ((null val-expr) nil)
      ((string-equal attr-name "nonce")
       (let ((static-str (%static-attr-string val-expr)))
         (cond
           (static-str
            (if (zerop (length static-str))
                nil
                `(effect-html:html-sink-attr ,sink-var "nonce" ,static-str)))
           (t
            (let ((nonce-sym (gensym "NONCE-")))
              `(coalton:let ((,nonce-sym ,val-expr))
                 (coalton:if (effect:str-empty? ,nonce-sym)
                   (effect:eff-unit)
                   (effect-html:html-sink-attr ,sink-var "nonce" ,nonce-sym))))))))
      (t
       (let ((static-str (%static-attr-string val-expr)))
         (cond
           ((and static-str (html-url-attr-p attr-name))
            (unless (mandrill-formal-kernels:html-sec-safe-url-codes-p (%string->byte-list static-str))
              (html-compile-error
               "Unsafe static URL ~S in attribute ~S: rejected by ACL2 html-sec-safe-url-codes-p"
               static-str attr-name))
            `(effect-html:html-sink-url-attr ,sink-var ,attr-name ,static-str))
           (static-str
            `(effect-html:html-sink-attr ,sink-var ,attr-name ,static-str))
           ((html-url-attr-p attr-name)
            `(effect-html:html-sink-url-attr ,sink-var ,attr-name ,val-expr))
           (t
            `(effect-html:html-sink-attr-val ,sink-var ,attr-name ,val-expr)))))))

  (defun compile-element-form (sink-var raw-tag rest-forms)
    (multiple-value-bind (tag-name void-p) (validate-static-tag-name raw-tag)
      (multiple-value-bind (attrs children) (split-attrs-and-children tag-name rest-forms)
        (let* ((form-p (string-equal tag-name "form"))
               (csrf-entry       (when form-p (assoc "csrf" attrs :test #'string-equal)))
               (csrf-req-entry   (when form-p (assoc "csrf-req" attrs :test #'string-equal)))
               (csrf-field-entry (when form-p (assoc "csrf-field" attrs :test #'string-equal))))
          (when (and csrf-entry csrf-req-entry)
            (html-compile-error "<form> cannot specify both :csrf and :csrf-req simultaneously"))
          (when (and void-p children)
            (html-compile-error "HTML5 void element <~A> cannot have child nodes: ~S" tag-name children))
          (cond
            (csrf-req-entry
             (unless *form-csrf-req-expander*
               (html-compile-error
                "<form :csrf-req ...> requires a registered CSRF expander hook (load `cl/mer` or call `effect-html-internal:register-form-csrf-req-expander`)"))
             (let* ((action-entry (assoc "action" attrs :test #'string-equal))
                    (method-entry (assoc "method" attrs :test #'string-equal))
                    (method-raw   (if method-entry (cdr method-entry) "post"))
                    (method-expr  (or (%static-attr-string method-raw) method-raw))
                    (field-raw    (if csrf-field-entry (cdr csrf-field-entry) "csrf_token"))
                    (field-expr   (or (%static-attr-string field-raw) field-raw))
                    (other-attrs  (remove-if (lambda (p)
                                               (member (car p) '("action" "csrf" "csrf-req" "csrf-field")
                                                       :test #'string-equal))
                                             attrs))
                    (attr-steps   (remove nil (mapcar (lambda (p) (compile-attr-emission sink-var (car p) (cdr p)))
                                                      other-attrs)))
                    (child-steps  (remove nil (mapcar (lambda (ch) (compile-html-node sink-var ch)) children))))
               (funcall *form-csrf-req-expander*
                        :sink-var    sink-var
                        :req-expr    (cdr csrf-req-entry)
                        :method-expr method-expr
                        :action-expr (when action-entry (cdr action-entry))
                        :field-expr  field-expr
                        :attr-steps  attr-steps
                        :child-steps child-steps)))
            (t
             (let* ((clean-attrs (if form-p
                                     (remove-if (lambda (p)
                                                  (or (string-equal (car p) "csrf")
                                                      (string-equal (car p) "csrf-field")))
                                                attrs)
                                     attrs))
                    (csrf-steps
                      (when csrf-entry
                        (let* ((tok-sym    (gensym "CSRF-TOK-"))
                               (field-raw  (if csrf-field-entry (cdr csrf-field-entry) "csrf_token"))
                               (field-expr (or (%static-attr-string field-raw) field-raw)))
                          (list `(coalton:let ((,tok-sym ,(cdr csrf-entry)))
                                   (effect:eff-when (effect:non-empty? ,tok-sym)
                                     (effect-html:csrf-hidden-input ,sink-var ,field-expr ,tok-sym)))))))
                    (attr-steps (remove nil (mapcar (lambda (p) (compile-attr-emission sink-var (car p) (cdr p)))
                                                    clean-attrs))))
               (if void-p
                   ;; Pass `is-void = False` when attributes follow so Rust keeps open tag pending for attrs.
                   (if (null attr-steps)
                       `(effect-html:html-sink-open-tag ,sink-var ,tag-name coalton:True)
                       (combine-html-steps
                        (cons `(effect-html:html-sink-open-tag ,sink-var ,tag-name coalton:False) attr-steps)))
                   (combine-html-steps
                    (append (list `(effect-html:html-sink-open-tag ,sink-var ,tag-name coalton:False))
                            attr-steps
                            csrf-steps
                            (mapcar (lambda (ch) (compile-html-node sink-var ch)) children)
                            (list `(effect-html:html-sink-close-tag ,sink-var ,tag-name))))))))))))

  ;; Special template forms & node compiler ------------------------------------

  (defun %parse-script-json-args (sink-var args)
    (let ((val-expr nil) (has-val nil) (id-expr nil) (nonce-expr nil) (rest args))
      (loop while (consp rest) do
        (cond
          ((keywordp (car rest))
           (when (null (cdr rest))
             (html-compile-error "script-json option ~S is missing its value" (car rest)))
           (case (car rest)
             (:id       (setf id-expr (cadr rest)))
             (:nonce    (setf nonce-expr (cadr rest)))
             (otherwise (html-compile-error "Unknown script-json option ~S (supported: :id :nonce)" (car rest))))
           (setf rest (cddr rest)))
          ((not has-val)
           (setf val-expr (car rest) has-val t rest (cdr rest)))
          (t (html-compile-error "Unexpected extra argument to script-json: ~S" (car rest)))))
      (unless has-val
        (html-compile-error "script-json requires a Coalton `JsonEncode` value expression"))
      `(effect-html:html-emit-script-json
        ,sink-var
        ,(if id-expr `(coalton:Some ,id-expr) 'coalton:None)
        ,(if nonce-expr `(coalton:Some ,nonce-expr) 'coalton:None)
        ,val-expr)))

  (defun %direct-sink-effect-head-p (sym)
    (member sym '(effect-html:html-sink-open-tag effect-html:html-sink-attr
                  effect-html:html-sink-attr-val effect-html:html-sink-bool-attr
                  effect-html:html-sink-url-attr effect-html:html-sink-text
                  effect-html:html-sink-trusted effect-html:html-sink-raw-script-json
                  effect-html:html-sink-close-tag effect-html:html-sink-checkpoint
                  effect-html:html-sink-rollback effect-html:html-emit-script-json
                  effect:eff-unit)
            :test #'eq))

  (defun %auto-thread-sink (sink-var form short-arity usage)
    (let ((argc (length (cdr form))))
      (cond
        ((= argc short-arity) (list* (car form) sink-var (cdr form)))
        ((= argc (1+ short-arity)) form)
        (t (html-compile-error "~A expects ~A, got ~S" (car form) usage form)))))

  (defun %validate-each-binding (form label)
    (let ((binding (cadr form)))
      (unless (and (consp binding) (symbolp (car binding))
                   (consp (cdr binding)) (null (cddr binding)))
        (html-compile-error "~A expects `(~A (item list-expr) body...)`, got ~S" label label form))
      (values (car binding) (cadr binding) (cddr form))))

  (defun compile-html-sequence (sink-var forms)
    (combine-html-steps (mapcar (lambda (f) (compile-html-node sink-var f)) forms)))

  (defun compile-html-node (sink-var form)
    (cond
      ((null form) nil)
      ((stringp form) `(effect-html:html-sink-text ,sink-var ,form))
      ((integerp form) `(effect-html:html-sink-text ,sink-var ,(princ-to-string form)))
      ((atom form) `(effect-html:html-text-value ,sink-var ,form))
      ((eq (car form) :suspense-slots)
       (html-compile-error "(:suspense-slots ...) is only valid inside (html-suspense ...)"))
      ((eq (car form) :doctype)
       (when (cdr form)
         (html-compile-error "(:doctype) does not accept children: ~S" form))
       `(effect-html:html-doctype ,sink-var))
      ((or (keywordp (car form)) (stringp (car form)))
       (compile-element-form sink-var (car form) (cdr form)))
      ((eq (car form) 'raw-html)
       (html-compile-error
        "raw-html is forbidden: unescaped raw HTML injection bypasses crates/effect_html::HtmlSink security invariants. Use typed def-html / html-frag elements instead."))
      ((eq (car form) 'each)
       (multiple-value-bind (var list-expr body) (%validate-each-binding form "each")
         `(effect:eff-void
           (effect:eff-for-each ,list-expr
             (coalton:fn (,var) ,(compile-html-sequence sink-var body))))))
      ((eq (car form) 'when-html)
       (when (null (cdr form))
         (html-compile-error "when-html expects `(when-html cond-expr body...)`, got ~S" form))
       (let ((cond-expr (cadr form)) (body (cddr form)))
         (cond
           ((%static-true-p cond-expr)  (compile-html-sequence sink-var body))
           ((%static-false-p cond-expr) '(effect:eff-unit))
           (t `(effect:eff-when ,cond-expr ,(compile-html-sequence sink-var body))))))
      ((eq (car form) 'coalton:if)
       (unless (= (length form) 4)
         (html-compile-error "if inside HTML expects `(if cond then-node else-node)`, got ~S" form))
       `(coalton:if ,(second form)
          ,(or (compile-html-node sink-var (third form)) '(effect:eff-unit))
          ,(or (compile-html-node sink-var (fourth form)) '(effect:eff-unit))))
      ((eq (car form) 'coalton:match)
       (unless (and (consp (cdr form)) (consp (cddr form)))
         (html-compile-error "match inside HTML expects `(match expr (pattern node...) ...)`, got ~S" form))
       `(coalton:match ,(second form)
          ,@(mapcar (lambda (arm)
                      (unless (consp arm)
                        (html-compile-error "match arm inside HTML must be `(pattern node...)`, got ~S" arm))
                      `(,(car arm) ,(compile-html-sequence sink-var (cdr arm))))
                    (cddr form))))
      ((eq (car form) 'coalton:let)
       (unless (and (consp (cdr form)) (listp (second form)) (consp (cddr form)))
         (html-compile-error "let inside HTML expects `(let ((var expr) ...) body...)`, got ~S" form))
       `(coalton:let ,(second form)
          ,(compile-html-sequence sink-var (cddr form))))
      ((eq (car form) 'script-json) (%parse-script-json-args sink-var (cdr form)))
      ((eq (car form) 'html-frag)   (compile-html-sequence sink-var (cdr form)))
      ((and (symbolp (car form)) (gethash (car form) *html-macro-expanders*))
       (funcall (gethash (car form) *html-macro-expanders*) sink-var (cdr form)))
      ((eq (car form) 'effect-html:csrf-hidden-input)
       (%auto-thread-sink sink-var form 2 "`(csrf-hidden-input field token)` or `(csrf-hidden-input sink field token)`"))
      ((eq (car form) 'effect-html:html-sink-trusted)
       (%auto-thread-sink sink-var form 1 "`(html-sink-trusted attested-markup)` or `(html-sink-trusted sink attested-markup)`"))
      ((and (symbolp (car form)) (%direct-sink-effect-head-p (car form))) form)
      ((and (symbolp (car form)) (gethash (car form) *defined-html-components*))
       `(,form ,sink-var))
      (t `(effect-html:html-text-value ,sink-var ,form))))

  ;; Typed parameter & signature helpers (`def-html`, `def-page`)

  (defun %normalize-html-capability (cap)
    "Normalize one `:capabilities` entry into a Coalton `(Class :r)` constraint.
     Accepts keyword names (`:runtime`, `:i18n`, ...), bare class symbols (`eff:HasRuntime`, ...),
     or explicit constraint lists (`(eff:HasRuntime :r)`)."
    (cond
      ((consp cap) cap)
      ((keywordp cap)
       (let ((entry (assoc cap *html-capability-keywords* :test #'eq)))
         (unless entry
           (html-compile-error "Unknown :capabilities keyword ~S in def-html" cap))
         (list (cdr entry) ':r)))
      ((symbolp cap) (list cap ':r))
      (t (html-compile-error "Invalid :capabilities entry ~S in def-html" cap))))

  (defun %normalize-html-capabilities (caps)
    (when caps
      (let ((items (if (listp caps) caps (list caps))))
        (mapcar #'%normalize-html-capability items))))

  (defun %dedup-html-constraints (constraints)
    (let ((seen (make-hash-table :test #'equal))
          (out nil))
      (dolist (c constraints (nreverse out))
        (let ((key (if (consp c) (format nil "~A:~A" (first c) (second c)) (princ-to-string c))))
          (unless (gethash key seen)
            (setf (gethash key seen) t)
            (push c out))))))

  (defun %arrow-marker-symbol-p (sym)
    (and (symbolp sym) (string= (symbol-name sym) "=>")))

  (defun %infer-key-param-type (default-expr macro-name var-name)
    (cond
      ((stringp default-expr) 'coalton:String)
      ((or (eq default-expr 'coalton:True) (eq default-expr 'coalton:False)) 'coalton:Boolean)
      ((integerp default-expr) 'coalton:I64)
      (t (html-compile-error
          "~A &key parameter ~S has non-literal default ~S; write `(~A Type ~S)` to specify its Coalton type"
          macro-name var-name default-expr var-name default-expr))))

  (defun %key-marker-symbol-p (sym)
    (and (symbolp sym) (string= (symbol-name sym) "&KEY")))

  (defun %optional-marker-symbol-p (sym)
    (and (symbolp sym) (string= (symbol-name sym) "&OPTIONAL")))

  (defun parse-html-params (params macro-name &key untyped-resolver)
    "Parse positional + `&key` Coalton parameters for `def-html` / `def-page`.
     Supports:
     - Optional leading constraints: `((HasRuntime :r) (HasI18n :r) => ...)`
     - Positional: `(var Type)` or (when `untyped-resolver` is given) bare symbol `req`
     - Keyword (`&key`): `(var \"default\")`, `(var True)`, or `(var Type default)`.
     Forbids mixing `&optional` and `&key` (*Let Over Lambda* p. 64 fn. 20).
     Returns `(values constraints define-lambda-list pos-types key-sig-entries)`."
    (unless (listp params)
      (html-compile-error "~A expects a parameter list, got ~S" macro-name params))
    (when (and (some #'%optional-marker-symbol-p params) (some #'%key-marker-symbol-p params))
      (html-compile-error "~A cannot mix &optional and &key in ~S" macro-name params))
    (let* ((arrow-pos (position-if #'%arrow-marker-symbol-p params))
           (raw-constraints (when arrow-pos (subseq params 0 arrow-pos)))
           (constraints (cond
                          ((null raw-constraints) nil)
                          ((consp (car raw-constraints)) raw-constraints)
                          (t (list raw-constraints))))
           (param-specs (if arrow-pos (subseq params (1+ arrow-pos)) params))
           (in-key nil)
           (pos-names nil) (pos-types nil)
           (key-defs nil)  (key-sigs nil))
      (dolist (spec param-specs)
        (cond
          ((%key-marker-symbol-p spec)
           (when in-key (html-compile-error "~A duplicate &key marker in ~S" macro-name params))
           (setf in-key t))
          ((not in-key)
           (cond
             ((and (symbolp spec) untyped-resolver)
              (push spec pos-names)
              (push (funcall untyped-resolver spec) pos-types))
             ((and (consp spec) (symbolp (car spec)) (consp (cdr spec)) (null (cddr spec)))
              (push (car spec) pos-names)
              (push (effect-internal:resolve-type-spec (cadr spec)) pos-types))
             (t
              (html-compile-error "~A parameter entry must be `(name Type)`, got ~S" macro-name spec))))
          (t
           (cond
             ((and (consp spec) (= (length spec) 2) (symbolp (first spec)))
              (let* ((vname (first spec))
                     (def   (second spec))
                     (vtype (%infer-key-param-type def macro-name vname))
                     (kw    (intern (symbol-name vname) :keyword)))
                (push (list vname def) key-defs)
                (push (list kw vtype) key-sigs)))
             ((and (consp spec) (= (length spec) 3) (symbolp (first spec)))
              (let* ((vname (first spec))
                     (vtype (effect-internal:resolve-type-spec (second spec)))
                     (def   (third spec))
                     (kw    (intern (symbol-name vname) :keyword)))
                (push (list vname def) key-defs)
                (push (list kw vtype) key-sigs)))
             (t
              (html-compile-error
               "~A &key parameter must be `(name default)` or `(name Type default)`, got ~S"
               macro-name spec))))))
      (let* ((pnames (nreverse pos-names))
             (ptypes (nreverse pos-types))
             (kdefs  (nreverse key-defs))
             (ksigs  (nreverse key-sigs))
             (define-params (if kdefs (append pnames (cons 'coalton:&key kdefs)) pnames)))
        (values constraints define-params ptypes ksigs))))

  (defun %interleave-star (types)
    (cond
      ((null types) (list (intern "VOID" *package*)))
      ((null (cdr types)) (list (car types)))
      (t (cons (car types) (cons 'cl:* (%interleave-star (cdr types)))))))

  (defun build-html-fn-type (constraints pos-types key-sigs return-type)
    (let* ((pos-part (cond
                       ((and (null pos-types) key-sigs) nil)
                       (t (%interleave-star pos-types))))
           (key-part (when key-sigs (cons 'coalton:&key key-sigs)))
           (fn-type  (append pos-part key-part (list 'coalton:-> return-type))))
      (cond
        ((null constraints) fn-type)
        ((null (cdr constraints)) (append (car constraints) (list 'coalton:=>) fn-type))
        (t (append constraints (list 'coalton:=>) fn-type)))))

  ;; Layout expansion, Balanced DSD Suspense tree splitting, & Datastar mode ---

  (defun %layout-empty-val-p (v)
    (or (null v) (eq v 'coalton:Nil)))

  (defun %substitute-layout-tree (tree bindings children)
    "Hygienically substitute declared layout parameter symbols and splice `:children`."
    (cond
      ((null tree) nil)
      ((symbolp tree)
       (let ((pair (assoc tree bindings :test #'eq)))
         (if pair
             (if (%layout-empty-val-p (cdr pair)) nil (cdr pair))
             tree)))
      ((consp tree)
       (loop for elt in tree
             if (eq elt :children)
               append children
             else if (and (symbolp elt) (assoc elt bindings :test #'eq)
                          (%layout-empty-val-p (cdr (assoc elt bindings :test #'eq))))
               append nil
             else
               collect (%substitute-layout-tree elt bindings children)))
      (t tree)))

  (defun %parse-layout-params (params name)
    (let ((rest params)
          (specs nil))
      (when (and rest (symbolp (car rest)) (string= (symbol-name (car rest)) "&KEY"))
        (setf rest (cdr rest)))
      (dolist (p rest (nreverse specs))
        (cond
          ((and (consp p) (= (length p) 2) (symbolp (first p)))
           (push (list (intern (symbol-name (first p)) :keyword) (first p) (second p)) specs))
          ((symbolp p)
           (push (list (intern (symbol-name p) :keyword) p nil) specs))
          (t
           (html-compile-error "def-layout ~S parameter must be `sym` or `(sym default)`, got ~S"
                               name p))))))

  (defun %expand-layout-nodes (name param-specs template-body args)
    (let ((supplied (make-hash-table :test 'eq))
          (rest args))
      (loop while (and rest (keywordp (car rest)) (cdr rest)) do
        (let ((k (pop rest)) (v (pop rest)))
          (unless (find k param-specs :key #'first :test #'eq)
            (html-compile-error "Layout ~S received unknown keyword option ~S (allowed: ~S)"
                                name k (mapcar #'first param-specs)))
          (setf (gethash k supplied) v)))
      (let ((bindings (loop for (kw sym def) in param-specs
                            collect (multiple-value-bind (val found-p) (gethash kw supplied)
                                      (cons sym (if found-p val def))))))
        (loop for form in template-body
              if (eq form :children) append rest
              else collect (%substitute-layout-tree form bindings rest)))))

  (defun %register-layout-expander! (name param-specs template-body)
    (setf (gethash name *html-layout-templates*) (cons param-specs template-body))
    (register-html-expander
     name
     (lambda (sink-var args)
       (compile-html-sequence sink-var (%expand-layout-nodes name param-specs template-body args)))))

  (defun %valid-slot-name-p (name)
    (and (stringp name) (plusp (length name))
         (loop for ch across name
               never (member (char-code ch) '(0 10 13) :test #'=))))

  (defun %suspense-slots-form-p (form)
    (and (consp form) (eq (car form) :suspense-slots)))

  (defun %tree-contains-suspense-slots-p (form)
    (cond
      ((%suspense-slots-form-p form) t)
      ((not (consp form)) nil)
      ((eq (car form) 'quote) nil)
      (t (some #'%tree-contains-suspense-slots-p (cdr form)))))

  (defun %compile-suspense-slots-block (slot-sink-var slot-forms)
    (when (null slot-forms)
      (html-compile-error "(:suspense-slots ...) requires at least one (:slot name body...) entry"))
    (let ((seen (make-hash-table :test #'equal)))
      (mapcar
       (lambda (entry)
         (unless (and (consp entry) (eq (car entry) :slot)
                      (consp (cdr entry)) (consp (cddr entry)))
           (html-compile-error
            "(:suspense-slots ...) entries must be `(:slot name body...)`, got ~S" entry))
         (let* ((raw-name (second entry))
                (slot-name (if (keywordp raw-name)
                               (%normalize-keyword-or-string raw-name)
                               raw-name))
                (body (cddr entry)))
           (when (stringp slot-name)
             (unless (%valid-slot-name-p slot-name)
               (html-compile-error
                "Invalid html-suspense :slot name ~S (must be non-empty without NUL/CR/LF)" slot-name))
             (when (gethash slot-name seen)
               (html-compile-error "Duplicate html-suspense :slot name ~S" slot-name))
             (setf (gethash slot-name seen) t))
           `(coalton-prelude:Tuple
             ,slot-name
             (coalton:fn (,slot-sink-var)
               ,(compile-html-sequence slot-sink-var body)))))
       slot-forms)))

  (defun %split-suspense-element (prefix-sink suffix-sink slot-sink raw-tag rest-forms)
    (multiple-value-bind (tag-name void-p) (validate-static-tag-name raw-tag)
      (when void-p
        (html-compile-error "(:suspense-slots ...) cannot appear inside HTML5 void element <~A>" tag-name))
      (multiple-value-bind (attrs children) (split-attrs-and-children tag-name rest-forms)
        (when (some (lambda (p) (%tree-contains-suspense-slots-p (cdr p))) attrs)
          (html-compile-error "(:suspense-slots ...) cannot appear inside an attribute value of <~A>" tag-name))
        (let* ((form-p (string-equal tag-name "form"))
               (csrf-entry       (when form-p (assoc "csrf" attrs :test #'string-equal)))
               (csrf-req-entry   (when form-p (assoc "csrf-req" attrs :test #'string-equal)))
               (csrf-field-entry (when form-p (assoc "csrf-field" attrs :test #'string-equal))))
          (when csrf-req-entry
            (html-compile-error "(:suspense-slots ...) cannot appear inside <form :csrf-req ...>"))
          (let* ((clean-attrs (if form-p
                                  (remove-if (lambda (p)
                                               (or (string-equal (car p) "csrf")
                                                   (string-equal (car p) "csrf-field")))
                                             attrs)
                                  attrs))
                 (csrf-steps
                   (when csrf-entry
                     (let* ((tok-sym    (gensym "CSRF-TOK-"))
                            (field-raw  (if csrf-field-entry (cdr csrf-field-entry) "csrf_token"))
                            (field-expr (or (%static-attr-string field-raw) field-raw)))
                       (list `(coalton:let ((,tok-sym ,(cdr csrf-entry)))
                                (effect:eff-when (effect:non-empty? ,tok-sym)
                                  (effect-html:csrf-hidden-input ,prefix-sink ,field-expr ,tok-sym)))))))
                 (attr-steps (remove nil (mapcar (lambda (p) (compile-attr-emission prefix-sink (car p) (cdr p)))
                                                 clean-attrs))))
            (multiple-value-bind (child-prefix child-suffix slot-tuples)
                (%split-suspense-sequence prefix-sink suffix-sink slot-sink children)
              (values
               (append (list `(effect-html:html-sink-open-tag ,prefix-sink ,tag-name coalton:False))
                       attr-steps
                       csrf-steps
                       child-prefix)
               (append child-suffix
                       (list `(effect-html:html-sink-close-tag ,suffix-sink ,tag-name)))
               slot-tuples)))))))

  (defun %split-suspense-node (prefix-sink suffix-sink slot-sink form)
    (cond
      ((%suspense-slots-form-p form)
       (values nil nil (%compile-suspense-slots-block slot-sink (cdr form))))
      ((and (consp form) (or (keywordp (car form)) (stringp (car form))))
       (%split-suspense-element prefix-sink suffix-sink slot-sink (car form) (cdr form)))
      ((and (consp form) (eq (car form) 'html-frag))
       (%split-suspense-sequence prefix-sink suffix-sink slot-sink (cdr form)))
      ((and (consp form) (symbolp (car form)) (gethash (car form) *html-layout-templates*))
       (let ((tpl (gethash (car form) *html-layout-templates*)))
         (%split-suspense-sequence
          prefix-sink suffix-sink slot-sink
          (%expand-layout-nodes (car form) (car tpl) (cdr tpl) (cdr form)))))
      (t
       (html-compile-error
        "(:suspense-slots ...) must be nested directly inside balanced static HTML elements (not inside ~S); hoist `let`/conditionals outside `html-suspense`"
        (if (consp form) (car form) form)))))

  (defun %split-suspense-sequence (prefix-sink suffix-sink slot-sink forms)
    (let ((before nil) (target nil) (after nil) (found nil))
      (dolist (f forms)
        (cond
          ((%tree-contains-suspense-slots-p f)
           (when found
             (html-compile-error "html-suspense document cannot contain multiple (:suspense-slots ...) blocks"))
           (setf found t target f))
          (found (push f after))
          (t     (push f before))))
      (unless found
        (html-compile-error "html-suspense document must contain exactly one (:suspense-slots ...) block"))
      (let ((prefix-before (remove nil (mapcar (lambda (f) (compile-html-node prefix-sink f)) (nreverse before))))
            (suffix-after  (remove nil (mapcar (lambda (f) (compile-html-node suffix-sink f)) (nreverse after)))))
        (multiple-value-bind (mid-prefix mid-suffix slot-tuples)
            (%split-suspense-node prefix-sink suffix-sink slot-sink target)
          (values (append prefix-before mid-prefix)
                  (append mid-suffix suffix-after)
                  slot-tuples)))))

  (defun %resolve-datastar-mode-expr (raw-mode)
    (case raw-mode
      ((nil :outer) 'effect-html:DatastarOuter)
      (:inner       'effect-html:DatastarInner)
      (:replace     'effect-html:DatastarReplace)
      (:prepend     'effect-html:DatastarPrepend)
      (:append      'effect-html:DatastarAppend)
      (:before      'effect-html:DatastarBefore)
      (:after       'effect-html:DatastarAfter)
      (:remove      'effect-html:DatastarRemove)
      (otherwise
       (if (keywordp raw-mode)
           (html-compile-error
            "Unknown datastar-patch :mode keyword ~S (expected :outer :inner :replace :prepend :append :before :after :remove)"
            raw-mode)
           raw-mode)))))

;; Public hygienic macros exported from `#:effect-html` ------------------------

(effect-internal:defmacro! raw-html (&rest forms)
  "Strictly rejected at macroexpansion time (Negative Proof #17)."
  (declare (ignore forms))
  (html-compile-error
   "raw-html is forbidden: unescaped raw HTML injection bypasses crates/effect_html::HtmlSink security invariants. Use typed def-html / html-frag elements instead."))

(effect-internal:defmacro! html-frag (&body body)
  "Compile Hiccup HTML forms into a reusable `(HtmlSink -> (Effect :r HtmlError Unit))` fragment."
  `(coalton:fn (,g!sink) ,(compile-html-sequence g!sink body)))

(effect-internal:defmacro! render-html (&body body)
  "Render Hiccup HTML forms directly to a UTF-8 String via a regional `HtmlSink` sized from verified `R`."
  `(effect-html:render-html-to-string
     (coalton:fn (,g!sink) ,(compile-html-sequence g!sink body))))

(effect-internal:defmacro! def-layout (name params &body body)
  "Define a compile-time-expanded HTML layout shell usable inside `def-html`, `def-page`, and `html-suspense`.
   Declared `&key` parameters are substituted into the template and `:children` splices
   all caller child forms directly into the active `HtmlSink` (zero closure overhead)."
  (unless (symbolp name)
    (html-compile-error "def-layout expects a symbol name, got ~S" name))
  (let ((export-opt :auto)
        (tpl-body body))
    (when (and (consp tpl-body) (eq (car tpl-body) :export))
      (setf export-opt (second tpl-body) tpl-body (cddr tpl-body)))
    (let ((param-specs (%parse-layout-params params name)))
      (%register-layout-expander! name param-specs tpl-body)
      (effect-internal:maybe-wrap-export
       export-opt (list name)
       `(eval-when (:compile-toplevel :load-toplevel :execute)
          (%register-layout-expander! ',name ',param-specs ',tpl-body)
          ',name)))))

(effect-internal:defmacro! def-html (name params &body body)
  "Define a typed, compile-time-validated Coalton HTML component returning `(HtmlSink -> (Effect :r HtmlError Unit))`.
   Supports positional params `(x Type)`, keyword params `&key (lang \"en\") (titles (List String) Nil)`,
   optional `:capabilities (eff:HasRuntime eff:HasClock ...)` / `:capabilities (:runtime :i18n ...)`,
   optional `:export cl:t`, and an optional leading docstring before the HTML body."
  (unless (symbolp name)
    (html-compile-error "def-html expects a symbol name, got ~S" name))
  (let ((extra-caps nil)
        (export-opt :auto)
        (docstring nil)
        (html-body body))
    (when (and (consp html-body) (stringp (car html-body)) (consp (cdr html-body)))
      (setf docstring (pop html-body)))
    (loop while (and (consp html-body) (keywordp (car html-body))) do
      (case (car html-body)
        (:capabilities
         (when (null (cdr html-body))
           (html-compile-error "def-html ~S option :capabilities is missing its value" name))
         (setf extra-caps (%normalize-html-capabilities (second html-body))
               html-body (cddr html-body)))
        (:export
         (when (null (cdr html-body))
           (html-compile-error "def-html ~S option :export is missing its value" name))
         (setf export-opt (second html-body)
               html-body (cddr html-body)))
        (otherwise (return))))
    (when (and (null docstring) (consp html-body) (stringp (car html-body)) (consp (cdr html-body)))
      (setf docstring (pop html-body)))
    (multiple-value-bind (constraints define-params pos-types key-sigs)
        (parse-html-params params 'def-html)
      (register-html-component name)
      (let* ((all-constraints (%dedup-html-constraints (append constraints extra-caps)))
             (ret-type '(effect-html:HtmlSink coalton:-> (effect:Effect :r effect-html:HtmlError coalton:Unit)))
             (full-type (build-html-fn-type all-constraints pos-types key-sigs ret-type))
             (compiled-body (compile-html-sequence g!sink html-body)))
        (effect-internal:maybe-wrap-export
         export-opt (list name)
         `(progn
            (eval-when (:compile-toplevel :load-toplevel :execute)
              (register-html-component ',name))
            (coalton:coalton-toplevel
              (coalton:declare ,name ,full-type)
              (coalton:define (,name ,@define-params)
                ,@(when docstring (list docstring))
                (coalton:fn (,g!sink) ,compiled-body)))))))))

(effect-internal:defmacro! html-suspense (&body body)
  "Compile a single balanced Hiccup HTML5 DSD Suspense document containing one
   `(:suspense-slots (:slot name body...) ...)` block into an immutable `(SuspenseDocument :r)`
   with mathematically balanced prefix/suffix emitters and zero manual `html-sink-*` calls."
  (multiple-value-bind (prefix-steps suffix-steps slot-tuples)
      (%split-suspense-sequence g!prefix-sink g!suffix-sink g!slot-sink body)
    (let ((final-prefix (append prefix-steps (list `(effect-html:html-sink-text ,g!prefix-sink ""))))
          (final-suffix (append suffix-steps (list `(effect-html:html-sink-text ,g!suffix-sink "")))))
      `(effect-html:SuspenseDocument
        (coalton:fn (,g!prefix-sink) ,(combine-html-steps final-prefix))
        (coalton:fn (,g!suffix-sink) ,(combine-html-steps final-suffix))
        (coalton:make-list ,@slot-tuples)))))

(effect-internal:defmacro! datastar-patch (&rest args)
  "Render a Datastar v1 SSE elements or signals frame backed strictly by Rust `HtmlSink`/`JsonWriter`
   with exact sizing derived from verified `R`."
  (let ((selector "") (mode nil) (signals-expr nil) (has-signals nil) (rest args))
    (loop while (and (consp rest) (keywordp (car rest))) do
      (when (null (cdr rest))
        (html-compile-error "datastar-patch option ~S is missing its value" (car rest)))
      (case (car rest)
        (:selector (setf selector (cadr rest)))
        (:mode     (setf mode (cadr rest)))
        (:signals  (setf signals-expr (cadr rest) has-signals t))
        (otherwise (html-compile-error
                    "Unknown datastar-patch option ~S (supported: :selector :mode :signals)"
                    (car rest))))
      (setf rest (cddr rest)))
    (if has-signals
        (progn
          (when rest
            (html-compile-error "datastar-patch :signals mode does not accept HTML element children: ~S" rest))
          `(effect-html:datastar-patch-signals ,signals-expr))
        (let ((mode-expr (%resolve-datastar-mode-expr mode)))
          `(effect-html:with-html-sink
             (coalton:fn (,g!sink)
               ,(if (null rest)
                    `(effect-html:datastar-patch-elements ,g!sink ,selector ,mode-expr)
                    `(effect-html:html-then
                      ,(compile-html-sequence g!sink rest)
                      (coalton:fn ()
                        (effect-html:datastar-patch-elements ,g!sink ,selector ,mode-expr))))))))))

(effect-internal:defmacro! each (binding &body body)
  "Emit HTML child nodes for each item of a Coalton list into the active `HtmlSink`."
  `(coalton:fn (,g!sink) ,(compile-html-node g!sink `(each ,binding ,@body))))

(effect-internal:defmacro! when-html (cond-expr &body body)
  "Conditionally emit HTML child nodes into the active `HtmlSink`."
  `(coalton:fn (,g!sink) ,(compile-html-node g!sink `(when-html ,cond-expr ,@body))))

(effect-internal:defmacro! script-json (&rest args)
  "Emit a typed `<script type=\"application/json\">` element serialized via Rust `JsonWriter`."
  `(coalton:fn (,g!sink) ,(%parse-script-json-args g!sink args)))
