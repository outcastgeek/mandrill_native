;;;; cl/effect_cms/definitions.lisp
;;;;
;;;; `maud`-free CMS resource specs (including full `contentmgmt2` model & relation
;;;; configuration + per-field form widgets), page/capability enums, `CmsError`,
;;;; `ToJsonValue` + Clojure-style `cms:data` builder, `cms-register-resource`,
;;;; `cms-set-translations`, `html5ever` `cms-sanitize-html`, and `chrono-tz`
;;;; `cms-validate-timezone` backed by `mandrill-ffi:cms-*`.

(in-package #:effect-cms)

;; Typed `CmsError` ------------------------------------------------------------

(eff:def-status-error CmsError (:unexpected CmsUnexpectedStatus
                                :to-status cms-error->status)
  (ffi:+mandrill-status-invalid-arg+        CmsInvalidArg)
  (ffi:+mandrill-status-invalid-config+     CmsInvalidConfig)
  (ffi:+mandrill-status-memory-underbudget+ CmsMemoryUnderbudget)
  (ffi:+mandrill-status-no-slot+            CmsNoSlot)
  (ffi:+mandrill-status-closed+             CmsRuntimeClosed)
  (ffi:+mandrill-status-timeout+            CmsTimeout)
  (ffi:+mandrill-status-cancelled+          CmsCancelled)
  (ffi:+mandrill-status-not-found+          CmsNotFound)
  (ffi:+mandrill-status-conflict+           CmsConflict)
  (ffi:+mandrill-status-unauthorized+       CmsUnauthorized)
  (ffi:+mandrill-status-forbidden+          CmsForbidden)
  (ffi:+mandrill-status-io-error+           CmsIoError)
  (ffi:+mandrill-status-protocol-error+     CmsProtocolError)
  (ffi:+mandrill-status-internal-defect+    CmsInternalDefect)
  (ffi:+mandrill-status-subsystem-disabled+ CmsSubsystemDisabled))

;; Canonical page kinds & reverse capability kinds -----------------------------

(eff:def-enum CmsPageKind (:prefix cms-page-kind
                           :code-type :u32
                           :code-fn cms-page-kind->u32
                           :from-code cms-page-kind-from-u32
                           :error (CmsError CmsInvalidArg)
                           :json cl:nil :sql cl:nil :html cl:nil)
  (CmsPageList      :list      :code ffi:+mandrill-cms-page-list+)
  (CmsPageDetail    :detail    :code ffi:+mandrill-cms-page-detail+)
  (CmsPageForm      :form      :code ffi:+mandrill-cms-page-form+)
  (CmsPageDashboard :dashboard :code ffi:+mandrill-cms-page-dashboard+))

(eff:def-enum CmsCapabilityKind (:prefix cms-capability-kind
                                 :code-type :u32
                                 :code-fn cms-capability-kind->u32
                                 :from-code cms-capability-kind-from-u32
                                 :error (CmsError CmsInvalidArg)
                                 :json cl:nil :sql cl:nil :html cl:nil)
  (CmsCapQueryList      :query-list      :code ffi:+mandrill-cms-cap-query-list+)
  (CmsCapQueryDetail    :query-detail    :code ffi:+mandrill-cms-cap-query-detail+)
  (CmsCapExecuteCommand :execute-command :code ffi:+mandrill-cms-cap-execute-command+)
  (CmsCapMediaStore     :media-store     :code ffi:+mandrill-cms-cap-media-store+)
  (CmsCapTranslateKey   :translate-key   :code ffi:+mandrill-cms-cap-translate-key+))

;; Universal `ToJsonValue` typeclass for Clojure-style data specs --------------

(coalton-toplevel

  (define-class (ToJsonValue :a)
    "Project typed Coalton values into `eff:JsonValue` for Rust `JsonWriter` serialization."
    (to-json-value (:a -> eff:JsonValue)))

  (define-instance (ToJsonValue eff:JsonValue)
    (define (to-json-value v) v))

  (define-instance (ToJsonValue String)
    (define (to-json-value s) (eff:JsonString s)))

  (define-instance (ToJsonValue I64)
    (define (to-json-value n) (eff:JsonInt n)))

  (define-instance (ToJsonValue I32)
    (define (to-json-value n) (eff:JsonInt (lisp (-> I64) (n) n))))

  (define-instance (ToJsonValue U32)
    (define (to-json-value n) (eff:JsonInt (lisp (-> I64) (n) n))))

  (define-instance (ToJsonValue U64)
    (define (to-json-value n) (eff:JsonInt (lisp (-> I64) (n) n))))

  (define-instance (ToJsonValue UFix)
    (define (to-json-value n) (eff:JsonInt (lisp (-> I64) (n) n))))

  (define-instance (ToJsonValue F64)
    (define (to-json-value f) (eff:JsonFloat f)))

  (define-instance (ToJsonValue Boolean)
    (define (to-json-value b) (eff:JsonBool b)))

  (define-instance (ToJsonValue :a => ToJsonValue (Optional :a))
    (define (to-json-value opt)
      (match opt
        ((None)   eff:JsonNull)
        ((Some v) (to-json-value v)))))

  (define-instance (ToJsonValue :a => ToJsonValue (List :a))
    (define (to-json-value xs)
      (eff:JsonArray (map to-json-value xs))))

  (define-instance (ToJsonValue eff:Params)
    (define (to-json-value params)
      (eff:params-to-json params)))

  ;; Resource feature flags & `CmsResourceSpec` --------------------------------

  (declare cms-flag-none U32)
  (define cms-flag-none 0)
  (declare cms-flag-localized U32)
  (define cms-flag-localized (lisp (-> U32) () ffi:+mandrill-cms-flag-localized+))
  (declare cms-flag-attachments U32)
  (define cms-flag-attachments (lisp (-> U32) () ffi:+mandrill-cms-flag-attachments+))
  (declare cms-flag-public-seo U32)
  (define cms-flag-public-seo (lisp (-> U32) () ffi:+mandrill-cms-flag-public-seo+))

  (declare cms-flags-or (U32 * U32 -> U32))
  (define (cms-flags-or a b) (lisp (-> U32) (a b) (cl:logior a b)))

  (declare cms-combine-flags ((List U32) -> U32))
  (define (cms-combine-flags flags) (fold cms-flags-or 0 flags)))

(eff:def-record CmsFieldOption (:prefix cms-field-option)
  (:value :string)
  (:label :string))

(eff:def-record CmsFormFieldSpec (:prefix cms-form-field)
  (:key             :string)
  (:widget          :string)
  (:name            :string)
  (:input-id        :string)
  (:label           :string)
  (:placeholder     :string)
  (:help-text       :string)
  (:description     :string)
  (:secondary-name  :string)
  (:secondary-id    :string)
  (:default-value   :string)
  (:secondary-value :string)
  (:options         (:list CmsFieldOption))
  (:rows            :i64)
  (:required        :bool :accessor cms-form-field-required?))

(eff:def-record CmsFormSectionSpec (:prefix cms-form-section)
  (:key         :string)
  (:title       :string)
  (:description :string)
  (:fields      (:list CmsFormFieldSpec)))

(eff:def-record CmsResourceSpec (:prefix cms-resource)
  (:kind              :string)
  (:singular-label    :string)
  (:plural-label      :string)
  (:permission-prefix :string)
  (:default-page-size :u32)
  (:flags             :u32)
  (:form-sections     (:list CmsFormSectionSpec))
  (:model-config      (:opt eff:JsonValue)))

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %fold-cms-flags (flags)
    (cl:let ((mask 0))
      (cl:dolist (f flags mask)
        (cl:setf mask
                 (cl:logior mask
                            (cl:case f
                              (:none        0)
                              (:localized   ffi:+mandrill-cms-flag-localized+)
                              (:attachments ffi:+mandrill-cms-flag-attachments+)
                              (:public-seo  ffi:+mandrill-cms-flag-public-seo+)
                              (cl:otherwise
                               (cl:error "Unknown cms-resource flag ~S (supported: :none :localized :attachments :public-seo)"
                                         f))))))))

  (cl:defun %cms-kw-str (val)
    (cl:if (cl:keywordp val)
           (cl:string-downcase (cl:symbol-name val))
           val))

  (cl:defun %cms-perm-prefix (val)
    (cl:if (cl:keywordp val)
           (cl:substitute #\: #\/ (cl:string-downcase (cl:symbol-name val)))
           val))

  (cl:defun %cms-field-key-str (val)
    (cl:if (cl:keywordp val)
           (cl:substitute #\_ #\- (cl:string-downcase (cl:symbol-name val)))
           val))

  (cl:defparameter *cms-page-kind-table*
    '((:list      . CmsPageList)
      (:detail    . CmsPageDetail)
      (:form      . CmsPageForm)
      (:dashboard . CmsPageDashboard))
    "Data-driven lookup mapping page-kind keywords to `CmsPageKind` constructors.")

  (cl:defun %cms-page-kind-expr (val)
    (cl:let ((hit (cl:assoc val *cms-page-kind-table*)))
      (cl:if hit (cl:cdr hit) val)))

  (cl:defparameter *cms-widget-kinds*
    '((:text        . "text")
      (:textarea    . "textarea")
      (:select      . "select")
      (:tags        . "tags")
      (:tokens      . "tokens")
      (:datetime    . "datetime")
      (:date        . "date")
      (:time        . "time")
      (:password    . "password")
      (:checkbox    . "checkbox")
      (:boolean     . "boolean")
      (:number      . "number")
      (:integer     . "integer")
      (:duration    . "duration")
      (:url         . "url")
      (:hidden      . "hidden")
      (:collection  . "collection")
      (:localized   . "localized")
      (:media       . "media")
      (:typed-value . "typed_value"))
    "Data-driven lookup table mapping widget keywords to `effect_cms` `ResourceFieldKind` strings.")

  (cl:defparameter *cms-model-config-keys*
    '((:route-mode . "management_route_mode")
      (:display    . "display")
      (:list       . "list")
      (:detail     . "detail")
      (:dashboard  . "dashboard")
      (:filters    . "filters")
      (:actions    . "actions")
      (:widgets    . "widgets")
      (:relations  . "relations")
      (:seo        . "seo")
      (:sitemap    . "sitemap"))
    "Data-driven lookup table mapping `cms-resource` model clauses to `ResourceDefinition` JSON keys.")

  (cl:defun %cms-widget-str (val)
    "Validate and map a data-driven widget keyword to its `effect_cms` `ResourceFieldKind` string."
    (cl:if (cl:stringp val)
           val
           (cl:let ((hit (cl:assoc val *cms-widget-kinds*)))
             (cl:if hit
                    (cl:cdr hit)
                    (cl:error "Unknown cms-resource :widget ~S (supported: ~{~S~^ ~})"
                              val (cl:mapcar #'cl:car *cms-widget-kinds*))))))

  (cl:defun %cms-plist-literal-p (form)
    "True when FORM is a non-empty keyword plist `(:k1 v1 :k2 v2 ...)` representing a JSON object."
    (cl:and (cl:consp form)
            (cl:keywordp (cl:first form))
            (cl:not (cl:member (cl:first form) '(:arr :obj :val :raw)))
            (cl:evenp (cl:length form))))

  (cl:defun %cms-json-literal-list-p (form)
    "True when FORM is a literal list of nested objects or scalar data literals."
    (cl:and (cl:consp form)
            (cl:let ((hd (cl:first form)))
              (cl:or (%cms-plist-literal-p hd)
                     (cl:and (cl:consp hd) (cl:member (cl:first hd) '(:obj :arr :val)))
                     (cl:stringp hd)
                     (cl:keywordp hd)
                     (cl:numberp hd)
                     (cl:eq hd 'coalton:True)
                     (cl:eq hd 'coalton:False)))))

  (cl:defun %compile-cms-data-value (form)
    "Compile Clojure-style data literals (keyword plists, `(:obj ...)` exact-key maps,
     nested lists, scalars, or typed Coalton expressions via `ToJsonValue`) into a pure
     Coalton `eff:JsonValue` expression."
    (cl:cond
      ((cl:null form)                 '(eff:JsonArray coalton:Nil))
      ((cl:eq form 'coalton:Nil)      '(eff:JsonArray coalton:Nil))
      ((cl:eq form :null)             'eff:JsonNull)
      ((cl:eq form 'coalton:True)     '(eff:JsonBool coalton:True))
      ((cl:eq form 'coalton:False)    '(eff:JsonBool coalton:False))
      ((cl:stringp form)              `(eff:JsonString ,form))
      ((cl:keywordp form)             `(eff:JsonString ,(%cms-field-key-str form)))
      ((cl:integerp form)             `(eff:JsonInt ,form))
      ((cl:floatp form)               `(eff:JsonFloat ,(cl:coerce form 'cl:double-float)))
      ((cl:and (cl:consp form) (cl:eq (cl:first form) :obj))
       (%compile-cms-data-object (cl:rest form)))
      ((cl:and (cl:consp form) (cl:eq (cl:first form) :arr))
       (cl:if (cl:null (cl:rest form))
              '(eff:JsonArray coalton:Nil)
              `(eff:JsonArray (coalton:make-list ,@(cl:mapcar #'%compile-cms-data-value (cl:rest form))))))
      ((cl:and (cl:consp form) (cl:eq (cl:first form) :val))
       (cl:unless (cl:= (cl:length form) 2)
         (cl:error "cms:data (:val expr) expects exactly one expression, got ~S" form))
       `(to-json-value ,(cl:second form)))
      ((%cms-plist-literal-p form)
       (%compile-cms-data-object form))
      ((%cms-json-literal-list-p form)
       `(eff:JsonArray (coalton:make-list ,@(cl:mapcar #'%compile-cms-data-value form))))
      (cl:t
       `(to-json-value ,form))))

  (cl:defun %compile-cms-data-object (plist)
    "Compile an even keyword plist into `(eff:JsonObject (make-list (Tuple key val) ...))`."
    (cl:unless (cl:evenp (cl:length plist))
      (cl:error "cms:data object requires an even keyword plist, got ~S" plist))
    (cl:if (cl:null plist)
           '(eff:JsonObject coalton:Nil)
           `(eff:JsonObject
             (coalton:make-list
              ,@(cl:loop :for (k v) :on plist :by #'cl:cddr
                         :collect (cl:let ((ks (cl:cond
                                                 ((cl:keywordp k) (%cms-field-key-str k))
                                                 ((cl:stringp k)  k)
                                                 (cl:t (cl:error "cms:data object key must be keyword or string, got ~S" k)))))
                                    `(coalton-prelude:Tuple ,ks ,(%compile-cms-data-value v))))))))

  (cl:defun %compile-cms-form-field (form)
    (cl:unless (cl:and (cl:consp form) (cl:eq (cl:first form) :field) (cl:>= (cl:length form) 4))
      (cl:error "cms-resource :form field must be `(:field key :widget kind ...)`, got ~S" form))
    (cl:let* ((key-str (%cms-field-key-str (cl:second form)))
              (opts    (cl:cddr form))
              (widget cl:nil) (name "") (input-id "") (label "")
              (placeholder "") (help-text "") (description "")
              (secondary-name "") (secondary-id "") (default-value "")
              (secondary-value "") (options 'coalton:Nil) (rows 0) (required 'coalton:False))
      (cl:unless (cl:evenp (cl:length opts))
        (cl:error "cms-resource :field ~S requires an even keyword plist, got ~S" key-str opts))
      (cl:loop :for (k v) :on opts :by #'cl:cddr :do
        (cl:case k
          (:widget          (cl:setf widget (%cms-widget-str v)))
          (:name            (cl:setf name (%cms-field-key-str v)))
          (:input-id        (cl:setf input-id v))
          (:label           (cl:setf label v))
          (:placeholder     (cl:setf placeholder v))
          (:help            (cl:setf help-text v))
          (:description     (cl:setf description v))
          (:secondary-name  (cl:setf secondary-name (%cms-field-key-str v)))
          (:secondary-id    (cl:setf secondary-id v))
          (:default         (cl:setf default-value (%cms-kw-str v)))
          (:secondary-value (cl:setf secondary-value v))
          (:rows            (cl:setf rows v))
          (:required        (cl:setf required v))
          (:options
           (cl:unless (cl:listp v)
             (cl:error "cms-resource :field ~S :options must be a list of `(value label)` pairs" key-str))
           (cl:setf options
                    (cl:if (cl:null v)
                           'coalton:Nil
                           `(coalton:make-list
                             ,@(cl:mapcar
                                (cl:lambda (pair)
                                  (cl:unless (cl:and (cl:consp pair) (cl:= (cl:length pair) 2))
                                    (cl:error "cms-resource :options entry must be `(value label)`, got ~S" pair))
                                  `(CmsFieldOption ,(%cms-kw-str (cl:first pair)) ,(cl:second pair)))
                                v)))))
          (cl:otherwise
           (cl:error "Unknown cms-resource :field option ~S" k))))
      (cl:unless widget
        (cl:error "cms-resource :field ~S requires :widget" key-str))
      (cl:when (cl:and (cl:stringp widget)
                       (cl:or (cl:string= widget "textarea") (cl:string= widget "collection"))
                       (cl:integerp rows) (cl:<= rows 0))
        (cl:error "cms-resource :field ~S with :widget ~S requires explicit positive :rows" key-str widget))
      `(CmsFormFieldSpec ,key-str ,widget ,name ,input-id ,label ,placeholder ,help-text ,description
                         ,secondary-name ,secondary-id ,default-value ,secondary-value ,options ,rows ,required)))

  (cl:defun %compile-cms-form-section (sec)
    (cl:unless (cl:and (cl:consp sec) (cl:eq (cl:first sec) :section) (cl:>= (cl:length sec) 2))
      (cl:error "cms-resource :form section must be `(:section key [:title ...] [:description ...] (:field ...) ...)`, got ~S" sec))
    (cl:let ((sec-key (%cms-kw-str (cl:second sec)))
             (title "")
             (desc "")
             (fields cl:nil)
             (rest (cl:cddr sec)))
      (cl:loop :while (cl:and rest (cl:keywordp (cl:first rest))) :do
        (cl:let ((k (cl:pop rest))
                 (v (cl:pop rest)))
          (cl:case k
            (:title       (cl:setf title v))
            (:description (cl:setf desc v))
            (cl:otherwise (cl:error "Unknown cms-resource :section option ~S" k)))))
      (cl:dolist (item rest)
        (cl:push (%compile-cms-form-field item) fields))
      `(CmsFormSectionSpec ,sec-key ,title ,desc
                           ,(cl:if (cl:null fields)
                                   'coalton:Nil
                                   `(coalton:make-list ,@(cl:nreverse fields))))))

  (cl:defun %compile-cms-form (form-spec)
    (cl:cond
      ((cl:or (cl:null form-spec) (cl:eq form-spec 'coalton:Nil)) 'coalton:Nil)
      ((cl:listp form-spec)
       `(coalton:make-list ,@(cl:mapcar #'%compile-cms-form-section form-spec)))
      (cl:t (cl:error "cms-resource :form must be a list of `(:section ...)` forms, got ~S" form-spec))))

  (cl:defun %cms-canonical-locale (locale context)
    "Canonicalize keyword or literal string BCP-47 tag strictly via Rust `ffi:comptime-canonicalize-bcp47`."
    (cl:cond
      ((cl:keywordp locale)
       (cl:multiple-value-bind (canon st diag)
           (ffi:comptime-canonicalize-bcp47 (cl:symbol-name locale))
         (cl:unless (cl:= st ffi:+comptime-ok+)
           (cl:error "~A: invalid BCP-47 :locale ~S (~A)" context locale diag))
         canon))
      ((cl:stringp locale)
       (cl:if (cl:zerop (cl:length locale))
              ""
              (cl:multiple-value-bind (canon st diag)
                  (ffi:comptime-canonicalize-bcp47 locale)
                (cl:unless (cl:= st ffi:+comptime-ok+)
                  (cl:error "~A: invalid BCP-47 :locale ~S (~A)" context locale diag))
                canon)))
      (cl:t locale))))

(rt:defmacro! data (cl:&rest body)
  "Clojure-style data-driven builder producing a statically typed Coalton `eff:JsonValue`
   serialized strictly via Rust's regional `JsonWriter` (ZERO string-concatenated JSON):
     (cms:data :title \"Articles\" :manage-view True :items ((:id \"1\" :title \"Hello\")))
     (cms:data \"Kind\" \"articles\" \"Action\" \"create\")
     (cms:data (:arr \"create\" \"update\" \"delete\"))"
  (cl:cond
    ((cl:null body) '(eff:JsonObject coalton:Nil))
    ((cl:and (cl:= (cl:length body) 1) (cl:not (cl:keywordp (cl:first body))))
     (%compile-cms-data-value (cl:first body)))
    ((cl:and (cl:evenp (cl:length body))
             (cl:or (cl:keywordp (cl:first body)) (cl:stringp (cl:first body))))
     (%compile-cms-data-object body))
    (cl:t
     (cl:error "cms:data expects a keyword/string plist `(:k v ...)` or single data value, got ~S" body))))

(rt:defmacro! cms-resource (cl:&rest opts)
  "Data-driven Clojure/Malli constructor for `CmsResourceSpec` folding `:flags`, per-field `:form`
   widgets, AND full `contentmgmt2` `ResourceDefinition` + `relations` clauses at compile time:
     (cms:cms-resource
       :kind :articles :singular \"Article\" :plural \"Articles\"
       :permission-prefix :cms/articles :page-size 20
       :flags (:localized :attachments :public-seo)
       :route-mode :split
       :list (:layout :featured :sections (:featured :results))
       :filters ((:key :status :mode :single :options ((:value :published :label \"Published\"))))
       :relations ((:name :tags :cardinality :many-to-many :target :tags
                    :keys ((:source :id :target :id))
                    :editor (:control :multi-select :save-mode :patch :label-field :name)))
       :seo (:page-type :article :indexable-list True :indexable-detail True)
       :sitemap (:enabled True :change-frequency :weekly :priority 0.8)
       :form ((:section :identity :title \"Identity\"
                (:field :title  :widget :text   :label \"Title\" :required True)
                (:field :status :widget :select :label \"Status\" :default \"draft\"
                        :options ((\"draft\" \"Draft\") (\"published\" \"Published\"))))))"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "cms-resource requires an even keyword plist, got ~S" opts))
  (cl:let ((kind cl:nil) (singular cl:nil) (plural cl:nil)
           (perm-prefix cl:nil) (page-size cl:nil) (flags 0)
           (form-sections 'coalton:Nil) (model-pairs cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:let ((model-hit (cl:assoc k *cms-model-config-keys*)))
        (cl:cond
          (model-hit
           (cl:push `(coalton-prelude:Tuple ,(cl:cdr model-hit) ,(%compile-cms-data-value v))
                    model-pairs))
          ((cl:eq k :kind)              (cl:setf kind (%cms-kw-str v)))
          ((cl:eq k :singular)          (cl:setf singular v))
          ((cl:eq k :plural)            (cl:setf plural v))
          ((cl:eq k :permission-prefix) (cl:setf perm-prefix (%cms-perm-prefix v)))
          ((cl:eq k :page-size)         (cl:setf page-size v))
          ((cl:eq k :flags)
           (cl:setf flags
                    (cl:cond
                      ((cl:or (cl:null v) (cl:eq v 'coalton:Nil)) 0)
                      ((cl:listp v) (%fold-cms-flags v))
                      (cl:t (cl:error "cms-resource :flags must be a static keyword list, got ~S" v)))))
          ((cl:eq k :form)              (cl:setf form-sections (%compile-cms-form v)))
          (cl:t (cl:error "Unknown cms-resource option ~S" k)))))
    (cl:unless (cl:and kind singular plural perm-prefix page-size)
      (cl:error "cms-resource requires :kind, :singular, :plural, :permission-prefix, and :page-size"))
    (cl:let ((model-opt (cl:if (cl:null model-pairs)
                               'coalton-prelude:None
                               `(coalton-prelude:Some
                                 (eff:JsonObject (coalton:make-list ,@(cl:nreverse model-pairs)))))))
      `(%make-cms-resource-spec ,kind ,singular ,plural ,perm-prefix ,page-size ,flags ,form-sections ,model-opt))))

(rt:defmacro! list-query (cl:&key kind locale page page-size (search "") (filters 'coalton:Nil))
  "Data-driven Clojure/Malli builder for `CmsListQuery` (requires `:kind`, `:locale`, `:page`, `:page-size`):
     (cms:list-query :kind :articles :locale :en-US :page 1 :page-size 20 :search \"\" :filters Nil)"
  (cl:unless (cl:and kind locale page page-size)
    (cl:error "cms:list-query requires explicit :kind, :locale, :page, and :page-size"))
  `(%make-cms-list-query ,(%cms-kw-str kind)
                         ,(%cms-canonical-locale locale "cms:list-query")
                         ,page ,page-size ,search ,filters))

(rt:defmacro! detail-fields (cl:&body field-triples)
  "Data-driven Clojure builder for `(List CmsDetailField)`:
     (cms:detail-fields (:section \"Section\" sec) (:summary \"Summary\" sum))"
  (cl:if (cl:null field-triples)
         'coalton:Nil
         `(coalton:make-list
           ,@(cl:mapcar (cl:lambda (tr)
                          (cl:unless (cl:and (cl:consp tr) (cl:= (cl:length tr) 3))
                            (cl:error "cms:detail-fields entry must be (key label value), got ~S" tr))
                          (cl:let ((k (cl:first tr)))
                            `(CmsDetailField
                              ,(cl:if (cl:keywordp k)
                                      (cl:substitute #\_ #\- (cl:string-downcase (cl:symbol-name k)))
                                      k)
                              ,(cl:second tr)
                              ,(cl:third tr))))
                        field-triples))))

(coalton-toplevel

  (declare %cms-map-rt-error (eff:RuntimeError -> CmsError))
  (define (%cms-map-rt-error err)
    (match err
      ((eff:RtMemoryUnderbudget m) (CmsMemoryUnderbudget m))
      ((eff:RtInvalidArg m)        (CmsInvalidArg m))
      ((eff:RtSubsystemDisabled m) (CmsSubsystemDisabled m))
      (_                           (CmsProtocolError (eff:runtime-error-message err)))))

  (declare %cms-encode-json ((eff:HasCms :r) (eff:JsonEncode :a) => :a -> (eff:Effect :r CmsError String)))
  (define (%cms-encode-json val)
    "Serialize `val` through Rust's regional `JsonWriter` funded by verified `R`."
    (do
      (rt-h <- (eff:eff-asks eff:cms-handle))
      (eff:eff-map-error
       %cms-map-rt-error
       (eff:json-with-writer-on rt-h 0 (fn (w) (eff:json-write-into w val))))))

  (declare %make-cms-resource-spec
           (String * String * String * String * U32 * U32 * (List CmsFormSectionSpec) * (Optional eff:JsonValue)
            -> (Result CmsError CmsResourceSpec)))
  (define (%make-cms-resource-spec kind singular-label plural-label permission-prefix
                                   default-page-size flags form-sections model-config)
    (let ((unknown-bits
            (lisp (-> U32) (flags)
              (cl:logand flags
                         (cl:lognot (cl:logior ffi:+mandrill-cms-flag-localized+
                                               ffi:+mandrill-cms-flag-attachments+
                                               ffi:+mandrill-cms-flag-public-seo+))))))
      (cond
        ((eff:str-blank? kind)              (Err (CmsInvalidArg "cms-resource-spec: kind must not be empty")))
        ((eff:str-blank? singular-label)    (Err (CmsInvalidArg "cms-resource-spec: singular-label must not be empty")))
        ((eff:str-blank? plural-label)      (Err (CmsInvalidArg "cms-resource-spec: plural-label must not be empty")))
        ((eff:str-blank? permission-prefix) (Err (CmsInvalidArg "cms-resource-spec: permission-prefix must not be empty")))
        ((== default-page-size 0)           (Err (CmsInvalidConfig "cms-resource-spec: default-page-size must be >= 1")))
        ((not (== unknown-bits 0))          (Err (CmsInvalidConfig "cms-resource-spec: unrecognized feature flag bits set")))
        (True (Ok (CmsResourceSpec kind singular-label plural-label permission-prefix
                                   default-page-size flags form-sections model-config))))))

  (declare cms-resource-synced-permissions (CmsResourceSpec -> (List String)))
  (define (cms-resource-synced-permissions spec)
    (let ((pfx (.permission-prefix spec)))
      (make-list (eff:cat pfx ":view") (eff:cat pfx ":create")
                 (eff:cat pfx ":edit") (eff:cat pfx ":delete"))))

  (declare %json-obj-get-string (String * (List (Tuple String eff:JsonValue)) -> String))
  (define (%json-obj-get-string target pairs)
    (match (eff:find-key fst target pairs)
      ((Some (Tuple _ (eff:JsonString s))) s)
      (_ "")))

  (declare %extract-filter-spec-pairs ((List eff:JsonValue) -> (List (Tuple String String))))
  (define (%extract-filter-spec-pairs items)
    (match items
      ((Nil) Nil)
      ((Cons item rest)
       (match item
         ((eff:JsonObject fields)
          (let* ((k (%json-obj-get-string "key" fields))
                 (p (%json-obj-get-string "param" fields))
                 (eff-param (if (eff:str-blank? p) k p)))
            (if (eff:str-blank? k)
                (%extract-filter-spec-pairs rest)
                (Cons (Tuple k eff-param) (%extract-filter-spec-pairs rest)))))
         (_ (%extract-filter-spec-pairs rest))))))

  (declare cms-resource-filter-specs (CmsResourceSpec -> (List (Tuple String String))))
  (define (cms-resource-filter-specs spec)
    "Extract declared `(Tuple filter-key query-param)` pairs from `spec`'s `:filters` config."
    (match (.model-config spec)
      ((Some (eff:JsonObject pairs))
       (match (eff:find-key fst "filters" pairs)
         ((Some (Tuple _ (eff:JsonArray arr))) (%extract-filter-spec-pairs arr))
         (_ Nil)))
      (_ Nil)))

  ;; Registration, full `contentmgmt2` model config, & translations ------------

  (define (%cms-ffi ctx f)
    (do
      (rt-raw <- (eff:asks-rt eff:cms-handle))
      (eff:from-ffi-rt cms-error-from-status rt-raw ctx (fn () (f rt-raw)))))

  (declare %flatten-form-sections-plists ((List CmsFormSectionSpec) -> eff:RawVal))
  (define (%flatten-form-sections-plists sections)
    (let ((sec-key   (the (CmsFormSectionSpec -> String) cms-form-section-key))
          (sec-title (the (CmsFormSectionSpec -> String) cms-form-section-title))
          (sec-desc  (the (CmsFormSectionSpec -> String) cms-form-section-description))
          (sec-flds  (the (CmsFormSectionSpec -> (List CmsFormFieldSpec)) cms-form-section-fields))
          (f-key     (the (CmsFormFieldSpec -> String) cms-form-field-key))
          (f-widget  (the (CmsFormFieldSpec -> String) cms-form-field-widget))
          (f-name    (the (CmsFormFieldSpec -> String) cms-form-field-name))
          (f-id      (the (CmsFormFieldSpec -> String) cms-form-field-input-id))
          (f-label   (the (CmsFormFieldSpec -> String) cms-form-field-label))
          (f-ph      (the (CmsFormFieldSpec -> String) cms-form-field-placeholder))
          (f-help    (the (CmsFormFieldSpec -> String) cms-form-field-help-text))
          (f-desc    (the (CmsFormFieldSpec -> String) cms-form-field-description))
          (f-sname   (the (CmsFormFieldSpec -> String) cms-form-field-secondary-name))
          (f-sid     (the (CmsFormFieldSpec -> String) cms-form-field-secondary-id))
          (f-def     (the (CmsFormFieldSpec -> String) cms-form-field-default-value))
          (f-sval    (the (CmsFormFieldSpec -> String) cms-form-field-secondary-value))
          (f-opts    (the (CmsFormFieldSpec -> (List CmsFieldOption)) cms-form-field-options))
          (f-rows    (the (CmsFormFieldSpec -> I64) cms-form-field-rows))
          (f-req     (the (CmsFormFieldSpec -> Boolean) cms-form-field-required?))
          (o-val     (the (CmsFieldOption -> String) cms-field-option-value))
          (o-lbl     (the (CmsFieldOption -> String) cms-field-option-label)))
      (lisp (-> eff:RawVal)
          (sections sec-key sec-title sec-desc sec-flds
           f-key f-widget f-name f-id f-label f-ph f-help f-desc
           f-sname f-sid f-def f-sval f-opts f-rows f-req o-val o-lbl)
        (cl:let ((out cl:nil))
          (cl:dolist (s sections (cl:nreverse out))
            (cl:let ((sk (coalton:call-coalton-function sec-key s))
                     (st (coalton:call-coalton-function sec-title s))
                     (sd (coalton:call-coalton-function sec-desc s)))
              (cl:dolist (f (coalton:call-coalton-function sec-flds s))
                (cl:let ((opts-alist
                           (cl:mapcar (cl:lambda (opt)
                                        (cl:cons (coalton:call-coalton-function o-val opt)
                                                 (coalton:call-coalton-function o-lbl opt)))
                                      (coalton:call-coalton-function f-opts f))))
                  (cl:push (cl:list
                            :section-key sk :section-title st :section-description sd
                            :key (coalton:call-coalton-function f-key f)
                            :field-kind (coalton:call-coalton-function f-widget f)
                            :name (coalton:call-coalton-function f-name f)
                            :input-id (coalton:call-coalton-function f-id f)
                            :label (coalton:call-coalton-function f-label f)
                            :placeholder (coalton:call-coalton-function f-ph f)
                            :help-text (coalton:call-coalton-function f-help f)
                            :description (coalton:call-coalton-function f-desc f)
                            :secondary-name (coalton:call-coalton-function f-sname f)
                            :secondary-id (coalton:call-coalton-function f-sid f)
                            :default-value (coalton:call-coalton-function f-def f)
                            :secondary-value (coalton:call-coalton-function f-sval f)
                            :options opts-alist
                            :rows (coalton:call-coalton-function f-rows f)
                            :required (coalton:call-coalton-function f-req f)
                            :editor-sink-id 0)
                           out)))))))))

  (declare cms-set-resource-form-schema ((eff:HasCms :r) => String * (List CmsFormSectionSpec) -> (eff:Effect :r CmsError Unit)))
  (define (cms-set-resource-form-schema kind sections)
    "Sync declared per-field form widget sections for resource `kind` into Rust `effect_cms`."
    (let ((plists (%flatten-form-sections-plists sections)))
      (do
        (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-set-resource-form-schema: kind must not be empty"))
        (%cms-ffi "cms-set-resource-form-schema"
          (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw kind plists)
                         (rt:ffi-status (ffi:cms-set-resource-form-schema rt-raw kind plists))))))))

  (declare cms-configure-resource-model ((eff:HasCms :r) => String * eff:JsonValue -> (eff:Effect :r CmsError Unit)))
  (define (cms-configure-resource-model kind model-val)
    "Configure full `contentmgmt2` `ResourceDefinition` and validated relations for `kind` in Rust."
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-configure-resource-model: kind must not be empty"))
      (json-str <- (%cms-encode-json model-val))
      (%cms-ffi "cms-configure-resource-model"
        (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw kind json-str)
                       (rt:ffi-status (ffi:cms-configure-resource-model rt-raw kind json-str)))))))

  (declare cms-set-translations ((eff:HasCms :r) => String * (List (Tuple String String)) -> (eff:Effect :r CmsError Unit)))
  (define (cms-set-translations locale entries)
    "Register or merge localized UI message translations for `locale` in Rust `effect_cms`."
    (let ((alist (eff:pairs->cl-alist entries)))
      (%cms-ffi "cms-set-translations"
        (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw locale alist)
                       (rt:ffi-status (ffi:cms-set-translations rt-raw locale alist)))))))

  (declare cms-register-resource ((eff:HasCms :r) => CmsResourceSpec -> (eff:Effect :r CmsError (List String))))
  (define (cms-register-resource spec)
    (let ((kind       (.kind spec))
          (singular   (.singular-label spec))
          (plural     (.plural-label spec))
          (perm       (.permission-prefix spec))
          (page-sz    (.default-page-size spec))
          (flags      (.flags spec))
          (sections   (.form-sections spec))
          (model-opt  (.model-config spec)))
      (do
        (%cms-ffi "cms-register-resource"
          (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw kind singular plural perm page-sz flags)
                         (rt:ffi-status (ffi:cms-register-resource rt-raw kind singular plural perm page-sz :flags flags)))))
        (match sections
          ((Nil) (eff:eff-unit))
          (_     (cms-set-resource-form-schema kind sections)))
        (match model-opt
          ((None)      (eff:eff-unit))
          ((Some mval) (cms-configure-resource-model kind mval)))
        (eff:eff-succeed (cms-resource-synced-permissions spec)))))

  (declare cms-sanitize-html ((eff:HasCms :r) => String -> (eff:Effect :r CmsError String)))
  (define (cms-sanitize-html raw-html)
    (%cms-ffi "cms-sanitize-html"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw raw-html)
                     (rt:ffi-result (ffi:cms-sanitize-html rt-raw raw-html :capacity 0))))))

  (declare cms-validate-timezone ((eff:HasCms :r) => String -> (eff:Effect :r CmsError String)))
  (define (cms-validate-timezone tz)
    (do
      (eff:require (not (eff:str-blank? tz)) (CmsInvalidArg "cms-validate-timezone: timezone must not be empty"))
      (%cms-ffi "cms-validate-timezone"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw tz)
                       (rt:ffi-result (ffi:cms-validate-timezone rt-raw tz :capacity 0))))))))
