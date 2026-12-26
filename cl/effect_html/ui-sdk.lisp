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
                  ,@extra)))))

  (defun %negate-bool-expr (expr)
    (cond
      ((%static-true-p expr)  'coalton:False)
      ((%static-false-p expr) 'coalton:True)
      (t `(coalton-prelude:not ,expr))))

  (defun expand-ui-input-group (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-input-group nil args)
      (declare (ignore props))
      (compile-html-node sink-var `(:ui-input-group ,@extra ,@children))))

  (defun expand-ui-input-clear (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-input-clear '(:label) args)
      (when children
        (html-compile-error "ui-input-clear does not accept children: ~S" children))
      (compile-html-node sink-var
       `(:ui-input-clear
          (:button :type "button"
                   :aria-label ,(%prop-get props :label "Clear")
                   ,@extra)))))

  (defun expand-ui-textarea (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-textarea
                             '(:id :name :value :placeholder :rows :required :disabled :readonly)
                             args)
      (when children
        (html-compile-error "ui-textarea takes :value instead of child nodes: ~S" children))
      (let ((val (%prop-get props :value "")))
        (compile-html-node sink-var
         `(:ui-textarea
            (:textarea ,@(apply #'%opt-attrs
                                (list :id (%prop-get props :id)
                                      :name (%prop-get props :name)
                                      :placeholder (%prop-get props :placeholder)
                                      :rows (%prop-get props :rows)))
                       ,@(%present-attrs props :required :disabled :readonly)
                       ,@extra
                       ,val))))))

  (defun expand-ui-password-input (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-password-input
                             '(:name :id :autocomplete :placeholder :required :disabled :toggle-label)
                             args)
      (unless (%prop-present-p props :name)
        (html-compile-error "ui-password-input requires :name attribute"))
      (when children
        (html-compile-error "ui-password-input cannot take child nodes: ~S" children))
      (let ((name (%prop-get props :name)))
        (compile-html-node sink-var
         `(:ui-password-input :name ,name
                              ,@(%present-attrs props :required :disabled)
                              (:input :type "password"
                                      :name ,name
                                      :autocomplete ,(%normalize-ui-kw (%prop-get props :autocomplete "current-password"))
                                      ,@(%opt-attrs :id (%prop-get props :id)
                                                    :placeholder (%prop-get props :placeholder))
                                      ,@(%present-attrs props :required :disabled)
                                      ,@extra)
                              (:ui-password-input-toggle
                                (:button :type "button"
                                         :aria-label ,(%prop-get props :toggle-label "Toggle password visibility"))))))))

  (defun expand-ui-otp-input (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-otp-input '(:name :length :required :disabled) args)
      (unless (%prop-present-p props :name)
        (html-compile-error "ui-otp-input requires :name attribute"))
      (when children
        (html-compile-error "ui-otp-input cannot take child nodes: ~S" children))
      (let ((len (%prop-get props :length 6)))
        (unless (and (integerp len) (plusp len))
          (html-compile-error "ui-otp-input :length must be a positive integer literal, got ~S" len))
        (compile-html-node sink-var
         `(:ui-otp-input :name ,(%prop-get props :name)
                         :length ,len
                         ,@(%present-attrs props :required :disabled)
                         ,@extra
                         (:ui-otp-input-group
                           ,@(loop for idx from 0 below len
                                   collect `(:ui-otp-input-slot :index ,idx))))))))

  (defun expand-ui-checkbox (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-checkbox
                             '(:id :name :value :checked :disabled :required)
                             args)
      (when children
        (html-compile-error "ui-checkbox cannot take child nodes: ~S" children))
      (compile-html-node sink-var
       `(:ui-checkbox ,@(%opt-attrs :id (%prop-get props :id)
                                    :name (%prop-get props :name)
                                    :value (%prop-get props :value))
                      ,@(when (%prop-present-p props :checked)
                          (list :default-checked (%prop-get props :checked)))
                      ,@(%present-attrs props :disabled :required)
                      ,@extra
                      (:ui-checkbox-indicator)))))

  (defun expand-ui-checkbox-field (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-checkbox-field
                             '(:name :label :id :value :checked :disabled :required)
                             args)
      (unless (%prop-present-p props :name)  (html-compile-error "ui-checkbox-field requires :name attribute"))
      (unless (%prop-present-p props :label) (html-compile-error "ui-checkbox-field requires :label attribute"))
      (when children
        (html-compile-error "ui-checkbox-field cannot take child nodes: ~S" children))
      (compile-html-node sink-var
       `(:ui-field :name ,(%prop-get props :name)
                   ,@(%present-attrs props :required :disabled)
                   (:label
                     (ui-checkbox ,@(%opt-attrs :id (%prop-get props :id)
                                                :name (%prop-get props :name)
                                                :value (%prop-get props :value))
                                  ,@(%present-attrs props :checked :disabled :required)
                                  ,@extra)
                     (:span ,(%prop-get props :label)))))))

  (defun expand-ui-select (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-select
                             '(:id :name :default-value :placeholder :label :disabled :required)
                             args)
      (compile-html-node sink-var
       `(:ui-select ,@(%opt-attrs :id (%prop-get props :id)
                                  :name (%prop-get props :name)
                                  :default-value (%prop-get props :default-value))
                    ,@(%present-attrs props :disabled :required)
                    ,@extra
                    (:ui-select-trigger
                      (:button :type "button"
                               ,@(%opt-attrs :aria-label (%prop-get props :label))
                               (:ui-select-value ,@(%opt-attrs :placeholder (%prop-get props :placeholder)))))
                    (:ui-select-content :hidden t
                      (:ui-select-list ,@children))))))

  (defun expand-ui-select-item (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-select-item '(:value :disabled) args)
      (unless (%prop-present-p props :value)
        (html-compile-error "ui-select-item requires :value attribute"))
      (compile-html-node sink-var
       `(:ui-select-item :value ,(%prop-get props :value)
                         ,@(%present-attrs props :disabled)
                         ,@extra
                         (:ui-select-item-text ,@children)
                         (:ui-select-item-indicator)))))

  (defun expand-ui-number-input (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-number-input
                             '(:id :name :default-value :min :max :step :placeholder
                               :required :disabled :decrement-label :increment-label)
                             args)
      (when children
        (html-compile-error "ui-number-input cannot take child nodes: ~S" children))
      (let ((def-val (%prop-get props :default-value)))
        (compile-html-node sink-var
         `(:ui-number-input ,@(%opt-attrs :name (%prop-get props :name)
                                          :default-value def-val
                                          :min (%prop-get props :min)
                                          :max (%prop-get props :max)
                                          :step (%prop-get props :step))
                            ,@(%present-attrs props :required :disabled)
                            (:ui-number-input-group
                              (:ui-number-input-decrement
                                (:button :type "button"
                                         :aria-label ,(%prop-get props :decrement-label "Decrease")))
                              (:ui-number-input-control
                                (:input ,@(%opt-attrs :id (%prop-get props :id)
                                                      :name (%prop-get props :name)
                                                      :value def-val
                                                      :placeholder (%prop-get props :placeholder))
                                        ,@(%present-attrs props :required :disabled)
                                        ,@extra))
                              (:ui-number-input-increment
                                (:button :type "button"
                                         :aria-label ,(%prop-get props :increment-label "Increase")))))))))

  (defun expand-ui-date-picker (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-date-picker
                             '(:id :name :default-value :placeholder :required :disabled :trigger-label)
                             args)
      (when children
        (html-compile-error "ui-date-picker cannot take child nodes: ~S" children))
      (let ((def-val (%prop-get props :default-value)))
        (compile-html-node sink-var
         `(:ui-date-picker ,@(%opt-attrs :name (%prop-get props :name)
                                         :default-value def-val)
                           ,@(%present-attrs props :required :disabled)
                           (:ui-date-picker-input
                             (:input ,@(%opt-attrs :id (%prop-get props :id)
                                                   :name (%prop-get props :name)
                                                   :value def-val
                                                   :placeholder (%prop-get props :placeholder))
                                     ,@(%present-attrs props :required :disabled)
                                     ,@extra))
                           (:ui-date-picker-trigger
                             (:button :type "button"
                                      :aria-label ,(%prop-get props :trigger-label "Open calendar")))
                           (:ui-date-picker-content :hidden t))))))

  (defun expand-ui-time-input (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-time-input
                             '(:id :name :default-value :required :disabled)
                             args)
      (when children
        (html-compile-error "ui-time-input cannot take child nodes: ~S" children))
      (compile-html-node sink-var
       `(:ui-time-input ,@(%opt-attrs :id (%prop-get props :id)
                                      :name (%prop-get props :name)
                                      :default-value (%prop-get props :default-value))
                        ,@(%present-attrs props :required :disabled)
                        ,@extra))))

  (defun expand-ui-token-input (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-token-input
                             '(:id :name :default-value :placeholder :remove-label :disabled)
                             args)
      (when children
        (html-compile-error "ui-token-input cannot take child nodes: ~S" children))
      (compile-html-node sink-var
       `(:ui-token-input ,@(%opt-attrs :id (%prop-get props :id)
                                       :name (%prop-get props :name)
                                       :default-value (%prop-get props :default-value))
                         ,@(%present-attrs props :disabled)
                         ,@extra
                         (:ui-token-input-editor ,@(%opt-attrs :placeholder (%prop-get props :placeholder)))
                         (:template
                           (:ui-token-input-token
                             (:ui-token-input-token-remove
                               (:button :type "button"
                                        :aria-label ,(%prop-get props :remove-label "Remove item")))))))))

  (defun expand-ui-tabs (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-tabs '(:default-value :orientation) args)
      (compile-html-node sink-var
       `(:ui-tabs ,@(%opt-attrs :default-value (%prop-get props :default-value))
                  :orientation ,(%normalize-ui-kw (%prop-get props :orientation "horizontal"))
                  ,@extra
                  ,@children))))

  (defun expand-ui-tabs-list (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-tabs-list '(:label) args)
      (unless (%prop-present-p props :label)
        (html-compile-error "ui-tabs-list requires :label attribute"))
      (compile-html-node sink-var
       `(:ui-tabs-list :aria-label ,(%prop-get props :label) ,@extra ,@children))))

  (defun expand-ui-tabs-tab (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-tabs-tab '(:value :id :controls :disabled) args)
      (unless (%prop-present-p props :value)
        (html-compile-error "ui-tabs-tab requires :value attribute"))
      (compile-html-node sink-var
       `(:ui-tabs-tab :value ,(%prop-get props :value)
                      ,@(%present-attrs props :disabled)
                      (:button :type "button"
                               ,@(%opt-attrs :id (%prop-get props :id)
                                             :aria-controls (%prop-get props :controls))
                               ,@extra
                               ,@children)))))

  (defun expand-ui-tabs-panel (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-tabs-panel '(:value :id :labelled-by) args)
      (unless (%prop-present-p props :value)
        (html-compile-error "ui-tabs-panel requires :value attribute"))
      (compile-html-node sink-var
       `(:ui-tabs-panel :value ,(%prop-get props :value)
                        ,@(%opt-attrs :id (%prop-get props :id)
                                      :aria-labelledby (%prop-get props :labelled-by))
                        ,@extra
                        ,@children))))

  (defun expand-ui-dialog (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-dialog '(:title :description :open :close-label) args)
      (unless (%prop-present-p props :title)
        (html-compile-error "ui-dialog requires :title attribute"))
      (let* ((open-expr (%prop-get props :open nil))
             (hidden-expr (%negate-bool-expr open-expr))
             (desc (%prop-get props :description)))
        (compile-html-node sink-var
         `(:ui-dialog ,@(when (%prop-present-p props :open) (list :default-open open-expr))
                      ,@extra
                      (:ui-dialog-backdrop :hidden ,hidden-expr)
                      (:ui-dialog-content :hidden ,hidden-expr
                        (:ui-dialog-title ,(%prop-get props :title))
                        ,@(when (%non-empty-prop-p desc) (list `(:ui-dialog-description ,desc)))
                        ,@children
                        (:ui-dialog-close
                          (:button :type "button"
                                   :aria-label ,(%prop-get props :close-label "Close")))))))))

  (defun expand-ui-alert-dialog (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-alert-dialog
                             '(:trigger-label :title :description :confirm-label :confirm-prompt
                               :cancel-label :confirm-button-type :confirm-on-click :trigger-aria-label)
                             args)
      (dolist (req '(:trigger-label :title :description :confirm-label :confirm-prompt))
        (unless (%prop-present-p props req)
          (html-compile-error "ui-alert-dialog requires ~S attribute" req)))
      (when children
        (html-compile-error "ui-alert-dialog cannot take child nodes: ~S" children))
      (compile-html-node sink-var
       `(:ui-alert-dialog ,@extra
          (:ui-alert-dialog-trigger
            (:button :type "button"
                     ,@(%opt-attrs :aria-label (%prop-get props :trigger-aria-label))
                     ,(%prop-get props :trigger-label)))
          (:ui-alert-dialog-backdrop :hidden t)
          (:ui-alert-dialog-content :hidden t
            (:ui-alert-dialog-title ,(%prop-get props :title))
            (:ui-alert-dialog-description ,(%prop-get props :description))
            (:div :data-slot "row" :data-cms-part "dialog-actions"
              (:ui-alert-dialog-close
                (:button :type "button" ,(%prop-get props :cancel-label "Cancel")))
              (:ui-alert-dialog-close :value "confirm"
                (:button :type ,(%normalize-ui-kw (%prop-get props :confirm-button-type "submit"))
                         :data-agent-confirm ,(%prop-get props :confirm-prompt)
                         ,@(%opt-attrs :data-on\:click (%prop-get props :confirm-on-click))
                         ,(%prop-get props :confirm-label)))))))))

  (defun expand-ui-drawer (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-drawer '(:title :description :side :open :close-label) args)
      (unless (%prop-present-p props :title)
        (html-compile-error "ui-drawer requires :title attribute"))
      (let* ((open-expr (%prop-get props :open nil))
             (hidden-expr (%negate-bool-expr open-expr))
             (desc (%prop-get props :description)))
        (compile-html-node sink-var
         `(:ui-drawer :side ,(%normalize-ui-kw (%prop-get props :side "end"))
                      ,@(when (%prop-present-p props :open) (list :default-open open-expr))
                      ,@extra
                      (:ui-drawer-backdrop :hidden ,hidden-expr)
                      (:ui-drawer-content :hidden ,hidden-expr
                        (:ui-drawer-title ,(%prop-get props :title))
                        ,@(when (%non-empty-prop-p desc) (list `(:ui-drawer-description ,desc)))
                        ,@children
                        (:ui-drawer-close
                          (:button :type "button"
                                   :aria-label ,(%prop-get props :close-label "Close")))))))))

  (defun expand-ui-collapsible (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-collapsible '(:trigger-label :open) args)
      (unless (%prop-present-p props :trigger-label)
        (html-compile-error "ui-collapsible requires :trigger-label attribute"))
      (let* ((open-expr (%prop-get props :open nil))
             (hidden-expr (%negate-bool-expr open-expr)))
        (compile-html-node sink-var
         `(:ui-collapsible ,@(when (%prop-present-p props :open) (list :default-open open-expr))
                           ,@extra
                           (:ui-collapsible-trigger
                             (:button :type "button" ,(%prop-get props :trigger-label)))
                           (:ui-collapsible-panel :hidden ,hidden-expr ,@children))))))

  (defun expand-ui-carousel (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-carousel '(:label :prev-label :next-label) args)
      (unless (%prop-present-p props :label)
        (html-compile-error "ui-carousel requires :label attribute"))
      (compile-html-node sink-var
       `(:ui-carousel :aria-label ,(%prop-get props :label)
                      ,@extra
                      (:ui-carousel-viewport
                        (:ui-carousel-content ,@children))
                      (:ui-carousel-previous
                        (:button :type "button"
                                 :aria-label ,(%prop-get props :prev-label "Previous slide")))
                      (:ui-carousel-next
                        (:button :type "button"
                                 :aria-label ,(%prop-get props :next-label "Next slide")))
                      (:ui-carousel-indicator-group)))))

  (defun expand-ui-carousel-item (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-carousel-item nil args)
      (declare (ignore props))
      (compile-html-node sink-var `(:ui-carousel-item ,@extra ,@children))))

  (defun expand-ui-pagination (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-pagination '(:label :count :page) args)
      (dolist (req '(:label :count :page))
        (unless (%prop-present-p props req)
          (html-compile-error "ui-pagination requires ~S attribute" req)))
      (compile-html-node sink-var
       `(:ui-pagination :aria-label ,(%prop-get props :label)
                        :page-count ,(%prop-get props :count)
                        :page ,(%prop-get props :page)
                        ,@extra
                        (:ui-pagination-list ,@children)))))

  (defun expand-ui-stepper (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-stepper '(:default-value) args)
      (compile-html-node sink-var
       `(:ui-stepper ,@(%opt-attrs :default-value (%prop-get props :default-value))
                     ,@extra
                     ,@children))))

  (defun expand-ui-toolbar (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-toolbar '(:label) args)
      (unless (%prop-present-p props :label)
        (html-compile-error "ui-toolbar requires :label attribute"))
      (compile-html-node sink-var
       `(:ui-toolbar :aria-label ,(%prop-get props :label) ,@extra ,@children))))

  (defun expand-ui-separator (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-separator '(:orientation) args)
      (when children
        (html-compile-error "ui-separator cannot take child nodes: ~S" children))
      (compile-html-node sink-var
       `(:ui-separator :orientation ,(%normalize-ui-kw (%prop-get props :orientation "horizontal"))
                       ,@extra))))

  (defun expand-ui-navigation-menu (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-navigation-menu '(:label) args)
      (unless (%prop-present-p props :label)
        (html-compile-error "ui-navigation-menu requires :label attribute"))
      (compile-html-node sink-var
       `(:ui-navigation-menu :aria-label ,(%prop-get props :label)
                             ,@extra
                             (:ui-navigation-menu-list ,@children)))))

  (defun expand-ui-navigation-menu-link (sink-var args)
    (multiple-value-bind (props extra children)
        (%partition-ui-props 'ui-navigation-menu-link '(:href) args)
      (unless (%prop-present-p props :href)
        (html-compile-error "ui-navigation-menu-link requires :href attribute"))
      (compile-html-node sink-var
       `(:ui-navigation-menu-item
          (:ui-navigation-menu-link
            (:a :href ,(%prop-get props :href) ,@extra ,@children)))))))

;; Registration & standalone hygienic macros returning `(HtmlSink -> (Effect :r HtmlError Unit))`

(defmacro def-ui-component (name expander-fn)
  "Register EXPANDER-FN for template expansion inside `def-html` and emit standalone hygienic macro NAME."
  `(progn
     (eval-when (:compile-toplevel :load-toplevel :execute)
       (register-html-expander ',name #',expander-fn))
     (effect-internal:defmacro! ,name (&rest args)
       (list 'coalton:fn (list g!sink) (,expander-fn g!sink args)))))

(def-ui-component ui-sdk-csp-meta         expand-ui-sdk-csp-meta)
(def-ui-component ui-button               expand-ui-button)
(def-ui-component ui-link-button          expand-ui-link-button)
(def-ui-component ui-field                expand-ui-field)
(def-ui-component ui-input                expand-ui-input)
(def-ui-component ui-input-group          expand-ui-input-group)
(def-ui-component ui-input-clear          expand-ui-input-clear)
(def-ui-component ui-textarea             expand-ui-textarea)
(def-ui-component ui-password-input       expand-ui-password-input)
(def-ui-component ui-otp-input            expand-ui-otp-input)
(def-ui-component ui-checkbox             expand-ui-checkbox)
(def-ui-component ui-checkbox-field       expand-ui-checkbox-field)
(def-ui-component ui-select               expand-ui-select)
(def-ui-component ui-select-item          expand-ui-select-item)
(def-ui-component ui-number-input         expand-ui-number-input)
(def-ui-component ui-date-picker          expand-ui-date-picker)
(def-ui-component ui-time-input           expand-ui-time-input)
(def-ui-component ui-token-input          expand-ui-token-input)
(def-ui-component ui-tabs                 expand-ui-tabs)
(def-ui-component ui-tabs-list            expand-ui-tabs-list)
(def-ui-component ui-tabs-tab             expand-ui-tabs-tab)
(def-ui-component ui-tabs-panel           expand-ui-tabs-panel)
(def-ui-component ui-dialog               expand-ui-dialog)
(def-ui-component ui-alert-dialog         expand-ui-alert-dialog)
(def-ui-component ui-drawer               expand-ui-drawer)
(def-ui-component ui-collapsible          expand-ui-collapsible)
(def-ui-component ui-carousel             expand-ui-carousel)
(def-ui-component ui-carousel-item        expand-ui-carousel-item)
(def-ui-component ui-pagination           expand-ui-pagination)
(def-ui-component ui-stepper              expand-ui-stepper)
(def-ui-component ui-toolbar              expand-ui-toolbar)
(def-ui-component ui-separator            expand-ui-separator)
(def-ui-component ui-navigation-menu      expand-ui-navigation-menu)
(def-ui-component ui-navigation-menu-link expand-ui-navigation-menu-link)
