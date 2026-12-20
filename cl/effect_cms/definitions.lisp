;;;; cl/effect_cms/definitions.lisp
;;;;
;;;; `maud`-free CMS resource specs, page/capability enums, `CmsError`,
;;;; `cms-register-resource`, `html5ever` `cms-sanitize-html`, and `chrono-tz`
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

(coalton-toplevel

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

(eff:def-record CmsResourceSpec (:prefix cms-resource)
  (:kind              :string)
  (:singular-label    :string)
  (:plural-label      :string)
  (:permission-prefix :string)
  (:default-page-size :u32)
  (:flags             :u32))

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

(rt:defmacro! cms-resource (cl:&rest opts)
  "Data-driven keyword constructor for `CmsResourceSpec` folding `:flags` at compile time:
     (cms:cms-resource
       :kind :articles :singular \"Article\" :plural \"Articles\"
       :permission-prefix :cms/articles :page-size 20
       :flags (:localized :public-seo))"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "cms-resource requires an even keyword plist, got ~S" opts))
  (cl:let ((kind cl:nil) (singular cl:nil) (plural cl:nil)
           (perm-prefix cl:nil) (page-size cl:nil) (flags 0))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:kind              (cl:setf kind (%cms-kw-str v)))
        (:singular          (cl:setf singular v))
        (:plural            (cl:setf plural v))
        (:permission-prefix (cl:setf perm-prefix (%cms-perm-prefix v)))
        (:page-size         (cl:setf page-size v))
        (:flags
         (cl:setf flags
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton:Nil)) 0)
                    ((cl:listp v) (%fold-cms-flags v))
                    (cl:t (cl:error "cms-resource :flags must be a static keyword list, got ~S" v)))))
        (cl:otherwise
         (cl:error "Unknown cms-resource option ~S" k))))
    (cl:unless (cl:and kind singular plural perm-prefix page-size)
      (cl:error "cms-resource requires :kind, :singular, :plural, :permission-prefix, and :page-size"))
    `(%make-cms-resource-spec ,kind ,singular ,plural ,perm-prefix ,page-size ,flags)))

(rt:defmacro! list-query (cl:&key kind locale page page-size (search ""))
  "Data-driven Clojure/Malli builder for `CmsListQuery` (requires `:kind`, `:locale`, `:page`, `:page-size`):
     (cms:list-query :kind :articles :locale :en-US :page 1 :page-size 20 :search \"\")"
  (cl:unless (cl:and kind locale page page-size)
    (cl:error "cms:list-query requires explicit :kind, :locale, :page, and :page-size"))
  `(%make-cms-list-query ,(%cms-kw-str kind)
                         ,(%cms-canonical-locale locale "cms:list-query")
                         ,page ,page-size ,search))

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

  (declare %make-cms-resource-spec (String * String * String * String * U32 * U32 -> (Result CmsError CmsResourceSpec)))
  (define (%make-cms-resource-spec kind singular-label plural-label permission-prefix default-page-size flags)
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
        (True (Ok (CmsResourceSpec kind singular-label plural-label permission-prefix default-page-size flags))))))

  (declare cms-resource-synced-permissions (CmsResourceSpec -> (List String)))
  (define (cms-resource-synced-permissions spec)
    (let ((pfx (.permission-prefix spec)))
      (make-list (eff:cat pfx ":view") (eff:cat pfx ":create")
                 (eff:cat pfx ":edit") (eff:cat pfx ":delete"))))

  ;; Registration, `html5ever` sanitization, & `chrono-tz` validation ----------

  (define (%cms-ffi ctx f)
    (do
      (rt-raw <- (eff:asks-rt eff:cms-handle))
      (eff:from-ffi-rt cms-error-from-status rt-raw ctx (fn () (f rt-raw)))))

  (declare cms-register-resource ((eff:HasCms :r) => CmsResourceSpec -> (eff:Effect :r CmsError (List String))))
  (define (cms-register-resource spec)
    (let ((kind     (.kind spec))
          (singular (.singular-label spec))
          (plural   (.plural-label spec))
          (perm     (.permission-prefix spec))
          (page-sz  (.default-page-size spec))
          (flags    (.flags spec)))
      (eff:eff-map
       (fn (_) (cms-resource-synced-permissions spec))
       (%cms-ffi "cms-register-resource"
         (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw kind singular plural perm page-sz flags)
                        (rt:ffi-status (ffi:cms-register-resource rt-raw kind singular plural perm page-sz :flags flags))))))))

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
