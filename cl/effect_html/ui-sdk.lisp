;;;; cl/effect_html/ui-sdk.lisp
;;;;
;;;; Hygienic unstyled `@ui-sdk/web` custom-element helpers mirroring
;;;; `crates/effect_html/src/ui_sdk.rs`, lowering directly into `HtmlSink`
;;;; with all compile-time tag, attribute, URL, boolean, and ARIA-role checks.

(in-package #:effect-html-internal)

(eval-when (:compile-toplevel :load-toplevel :execute)

  ;; Shared prop helpers -------------------------------------------------------

  (defun %partition-ui-props (component-name known-keys args)
    (let ((known nil) (extra nil) (rest args))
      (loop while (and (consp rest) (keywordp (car rest))) do
        (when (null (cdr rest))
          (html-compile-error "~A option ~S is missing its value expression" component-name (car rest)))
        (let ((k (car rest)) (v (cadr rest)))
          (if (member k known-keys :test #'eq)
              (push (cons k v) known)
              (progn (push k extra) (push v extra)))
          (setf rest (cddr rest))))
      (values (nreverse known) (nreverse extra) rest)))

  (defun %prop-get (alist key &optional default)
    (let ((entry (assoc key alist :test #'eq)))
      (if entry (cdr entry) default)))

  (defun %prop-present-p (alist key)
    (not (null (assoc key alist :test #'eq))))

  (defun %non-empty-prop-p (v)
    (and v (not (and (stringp v) (zerop (length v))))))

  (defun %normalize-ui-kw (val)
    "Normalize keyword UI prop values (`:info`, `:success`, `:error`, `:submit`,
     `:button`, `:horizontal`, `:vertical`, `:status`, `:alert`, etc.) to lowercase strings."
    (if (keywordp val)
        (%normalize-keyword-or-string val)
        val))

  (defun %opt-attrs (&rest pairs)
    "Emit flat plist of `(key val)` entries whose VAL is non-NIL."
    (loop for (k v) on pairs by #'cddr when v collect k and collect v))

  (defun %present-attrs (props &rest keys)
    "Emit flat plist of `(key val)` entries for each key present in PROPS."
    (loop for k in keys
          when (%prop-present-p props k)
          collect k and collect (%prop-get props k)))

  ;; Component expanders -------------------------------------------------------

  (defun expand-ui-sdk-csp-meta (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-sdk-csp-meta '(:nonce) args)
      (let ((nonce-expr
              (cond
                ((%prop-present-p props :nonce)
                 (when children
                   (html-compile-error "ui-sdk-csp-meta does not accept children when :nonce is passed: ~S" children))
                 (%prop-get props :nonce))
                ((null children) nil)
                ((null (cdr children)) (car children))
                (t (html-compile-error
                    "ui-sdk-csp-meta expects `(ui-sdk-csp-meta [nonce])` or `(ui-sdk-csp-meta :nonce nonce)`, got ~S"
                    args)))))
        (compile-html-node sink-var
         `(:meta :property "csp-nonce" ,@(%opt-attrs :nonce nonce-expr) ,@extra)))))

  (defun expand-ui-button (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-button '(:type :disabled :name :value :form) args)
      (compile-html-node sink-var
       `(:ui-button
          (:button :type ,(%normalize-ui-kw (%prop-get props :type "button"))
                   ,@(%present-attrs props :disabled)
                   ,@(%opt-attrs :name (%prop-get props :name)
                                 :value (%prop-get props :value)
                                 :form (%prop-get props :form))
                   ,@extra
                   ,@children)))))

  (defun expand-ui-link-button (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-link-button '(:href :target :rel) args)
      (unless (%prop-present-p props :href)
        (html-compile-error "ui-link-button requires :href attribute"))
      (compile-html-node sink-var
       `(:ui-button
          (:a :href ,(%prop-get props :href)
              ,@(%opt-attrs :target (%normalize-ui-kw (%prop-get props :target))
                            :rel (%normalize-ui-kw (%prop-get props :rel)))
              ,@extra
              ,@children)))))

  (defun expand-ui-field (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-field
                             '(:name :label :description :error :invalid :required :disabled)
                             args)
      (unless (%prop-present-p props :name)  (html-compile-error "ui-field requires :name attribute"))
      (unless (%prop-present-p props :label) (html-compile-error "ui-field requires :label attribute"))
      (let* ((desc (%prop-get props :description))
             (err (%prop-get props :error))
             (invalid-present (%prop-present-p props :invalid))
             (effective-invalid (cond
                                  (invalid-present (%prop-get props :invalid))
                                  ((null err) nil)
                                  ((stringp err) (plusp (length err)))
                                  ((%static-false-p err) nil)
                                  (t `(effect:non-empty? ,err)))))
        (compile-html-node sink-var
         `(:ui-field :name ,(%prop-get props :name)
                     ,@(when (or invalid-present effective-invalid) (list :invalid effective-invalid))
                     ,@(%present-attrs props :required :disabled)
                     ,@extra
                     (:ui-field-label ,(%prop-get props :label))
                     ,@children
                     ,@(when (%non-empty-prop-p desc) (list `(:ui-field-description ,desc)))
                     (:ui-field-error ,@(when (%non-empty-prop-p err) (list err))))))))

  (defun expand-ui-input (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-input
                             '(:type :id :name :value :placeholder :autocomplete
                               :required :disabled :readonly)
                             args)
      (when children
        (html-compile-error "ui-input wraps void <input> and cannot take child nodes: ~S" children))
      (compile-html-node sink-var
       `(:ui-input
          (:input :type ,(%normalize-ui-kw (%prop-get props :type "text"))
                  ,@(%opt-attrs :id (%prop-get props :id)
                                :name (%prop-get props :name)
                                :value (%prop-get props :value)
                                :placeholder (%prop-get props :placeholder)
                                :autocomplete (%normalize-ui-kw (%prop-get props :autocomplete)))
                  ,@(%present-attrs props :required :disabled :readonly)
                  ,@extra))))))

;; Registration & standalone hygienic macros returning `(HtmlSink -> (Effect :r HtmlError Unit))`

(defmacro def-ui-component (name expander-fn)
  "Register EXPANDER-FN for template expansion inside `def-html` and emit standalone hygienic macro NAME."
  `(progn
     (eval-when (:compile-toplevel :load-toplevel :execute)
       (register-html-expander ',name #',expander-fn))
     (effect-internal:defmacro! ,name (&rest args)
       (list 'coalton:fn (list g!sink) (,expander-fn g!sink args)))))

(def-ui-component ui-sdk-csp-meta expand-ui-sdk-csp-meta)
(def-ui-component ui-button       expand-ui-button)
(def-ui-component ui-link-button  expand-ui-link-button)
(def-ui-component ui-field        expand-ui-field)
(def-ui-component ui-input        expand-ui-input)
