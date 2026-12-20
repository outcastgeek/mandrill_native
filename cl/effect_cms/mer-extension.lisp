;;;; cl/effect_cms/mer-extension.lisp
;;;;
;;;; Declarative `cl/mer` extension (`CmsExtensionSpec` + `mer-extension`)
;;;; exporting managed CMS routes, synced `<prefix>:{view,create,edit,delete}`
;;;; permissions, and enforcing BOTH `:cms-bytes > 0` AND compile-time
;;;; `(CmsStoreCapability :r)` + `(HasCms :r)` (Negative Proof #19).

(in-package #:effect-cms)

;; Managed route & extension descriptors ---------------------------------------

(eff:def-record CmsManagedRoute (:prefix cms-route)
  (:name          :string)
  (:method        :string)
  (:pattern       :string)
  (:permission    :string)
  (:page-kind     CmsPageKind)
  (:requires-csrf :bool :accessor cms-route-requires-csrf?))

(eff:def-record CmsExtensionSpec (:prefix cms-extension)
  (:route-prefix               :string)
  (:resources                  (:list CmsResourceSpec))
  (:routes                     (:list CmsManagedRoute))
  (:permissions                (:list :string))
  (:requires-cms-budget        :bool :accessor cms-extension-requires-cms-budget?)
  (:requires-store-capability  :bool :accessor cms-extension-requires-store-capability?))

(coalton-toplevel

  ;; Route & permission builders -----------------------------------------------

  (declare %starts-with-slash? (String -> Boolean))
  (define (%starts-with-slash? s)
    (lisp (-> Boolean) (s) (cl:and (cl:> (cl:length s) 0) (cl:char= (cl:char s 0) #\/))))

  (declare %strip-trailing-slash (String -> String))
  (define (%strip-trailing-slash s)
    (lisp (-> String) (s)
      (cl:if (cl:and (cl:> (cl:length s) 1) (cl:char= (cl:char s (cl:1- (cl:length s))) #\/))
             (cl:subseq s 0 (cl:1- (cl:length s)))
             s)))

  (define (%join-prefix prefix suffix)
    (if (== prefix "/") (eff:cat "/" suffix) (eff:cat prefix "/" suffix)))

  (define (%contains-string? target xs)
    (match xs
      ((Nil) False)
      ((Cons x rest) (or (== x target) (%contains-string? target rest)))))

  (define (%check-unique-kinds specs seen)
    (match specs
      ((Nil) (Ok Unit))
      ((Cons spec rest)
       (let ((k (cms-resource-kind spec)))
         (if (%contains-string? k seen)
             (Err (CmsConflict (eff:cat "mer-extension: duplicate CMS resource kind: " k)))
             (%check-unique-kinds rest (Cons k seen)))))))

  (define (%any-public-seo? specs)
    (match specs
      ((Nil) False)
      ((Cons spec rest)
       (let ((flags (cms-resource-flags spec)))
         (or (not (== (lisp (-> U32) (flags) (cl:logand flags ffi:+mandrill-cms-flag-public-seo+)) 0))
             (%any-public-seo? rest))))))

  (define (%routes-for-resource prefix spec)
    (let* ((kind     (cms-resource-kind spec))
           (perm     (cms-resource-permission-prefix spec))
           (p-view   (eff:cat perm ":view"))
           (p-create (eff:cat perm ":create"))
           (p-edit   (eff:cat perm ":edit"))
           (p-delete (eff:cat perm ":delete"))
           (base     (%join-prefix prefix kind)))
      (make-list
       (CmsManagedRoute (eff:cat "cms:" kind ":list")   "GET"  base                        p-view   CmsPageList   False)
       (CmsManagedRoute (eff:cat "cms:" kind ":new")    "GET"  (eff:cat base "/new")       p-create CmsPageForm   False)
       (CmsManagedRoute (eff:cat "cms:" kind ":create") "POST" base                        p-create CmsPageForm   True)
       (CmsManagedRoute (eff:cat "cms:" kind ":detail") "GET"  (eff:cat base "/{id}")      p-view   CmsPageDetail False)
       (CmsManagedRoute (eff:cat "cms:" kind ":edit")   "GET"  (eff:cat base "/{id}/edit") p-edit   CmsPageForm   False)
       (CmsManagedRoute (eff:cat "cms:" kind ":update") "POST" (eff:cat base "/{id}")      p-edit   CmsPageForm   True)
       (CmsManagedRoute (eff:cat "cms:" kind ":delete") "POST" (eff:cat base "/{id}/delete") p-delete CmsPageDetail True))))

  (define (%collect-all-routes prefix specs)
    (match specs
      ((Nil) Nil)
      ((Cons spec rest) (append (%routes-for-resource prefix spec) (%collect-all-routes prefix rest)))))

  (define (%collect-all-permissions specs)
    (match specs
      ((Nil) Nil)
      ((Cons spec rest) (append (cms-resource-synced-permissions spec) (%collect-all-permissions rest)))))

  (declare mer-extension (String * (List CmsResourceSpec) -> (Result CmsError CmsExtensionSpec)))
  (define (mer-extension route-prefix resources)
    (cond
      ((eff:str-blank? route-prefix)
       (Err (CmsInvalidConfig "mer-extension: route-prefix must not be empty")))
      ((not (%starts-with-slash? route-prefix))
       (Err (CmsInvalidConfig "mer-extension: route-prefix must start with '/'")))
      ((== (eff:list-count resources) 0)
       (Err (CmsInvalidConfig "mer-extension: at least one CmsResourceSpec is required")))
      (True
       (do
         (%check-unique-kinds resources Nil)
         (let norm-prefix = (%strip-trailing-slash route-prefix))
         (let dashboard = (CmsManagedRoute "cms:dashboard" "GET" norm-prefix "cms:dashboard:view" CmsPageDashboard False))
         (let sitemap =
           (if (%any-public-seo? resources)
               (singleton (CmsManagedRoute "cms:sitemap" "GET" (%join-prefix norm-prefix "sitemap.xml")
                                           "cms:sitemap:view" CmsPageList False))
               Nil))
         (Ok (CmsExtensionSpec norm-prefix resources
                               (Cons dashboard (append (%collect-all-routes norm-prefix resources) sitemap))
                               (%collect-all-permissions resources)
                               True True))))))

  ;; `:cms` budget validation & statically checked mounting (Neg Proof #19) ----

  (declare cms-validate-budget-enabled (eff:RawVal -> (Result CmsError U64)))
  (define (cms-validate-budget-enabled budget-plist-or-cfg)
    (let ((cms-bytes
            (lisp (-> I64) (budget-plist-or-cfg)
              (cl:cond
                ((ffi:budget-config-p budget-plist-or-cfg) (ffi:budget-config-cms-bytes budget-plist-or-cfg))
                ((cl:listp budget-plist-or-cfg)
                 (cl:let ((v (cl:getf budget-plist-or-cfg :cms-bytes 0)))
                   (cl:if (cl:integerp v) v -1)))
                (cl:t -1)))))
      (cond
        ((< cms-bytes 0)  (Err (CmsInvalidConfig "effect-cms:mer-extension received invalid budget descriptor")))
        ((== cms-bytes 0) (Err (CmsSubsystemDisabled
                                "effect-cms:mer-extension requires :cms budget (:cms-bytes > 0) enabled in Configurator")))
        (True             (Ok (lisp (-> U64) (cms-bytes) cms-bytes))))))

  (define (%register-extension-resources specs)
    (match specs
      ((Nil) (eff:eff-succeed Nil))
      ((Cons spec rest)
       (do
         (perms <- (cms-register-resource spec))
         (more  <- (%register-extension-resources rest))
         (eff:eff-succeed (append perms more))))))

  (declare %with-store-witness ((CmsStoreCapability :r) => (eff:Effect :r CmsError :a) -> (eff:Effect :r CmsError :a)))
  (define (%with-store-witness eff)
    (let ((witness (fn (q) (eff:eff-flat-map (cms-query-list q) (fn (_) eff)))))
      (progn (lisp (-> Boolean) (witness) (cl:if witness cl:t cl:t)) eff)))

  (declare cms-mount-extension ((eff:HasCms :r) (CmsStoreCapability :r) => CmsExtensionSpec * eff:RawVal -> (eff:Effect :r CmsError (List String))))
  (define (cms-mount-extension ext budget-plist-or-cfg)
    (%with-store-witness
     (do
       (eff:eff-from-result (cms-validate-budget-enabled budget-plist-or-cfg))
       (%register-extension-resources (.resources ext)))))

  ;; Single-source-of-truth resource & managed route-path lookup ---------------

  (declare cms-extension-resource (CmsExtensionSpec * String -> (Optional CmsResourceSpec)))
  (define (cms-extension-resource ext kind-str)
    "Look up a declared `CmsResourceSpec` inside `ext` by resource `kind-str`."
    (eff:find-key cms-resource-kind kind-str (.resources ext)))

  (declare cms-route-path (CmsExtensionSpec * String * String -> (Result CmsError String)))
  (define (cms-route-path ext kind-str action-str)
    "Resolve the managed route path for `kind-str` + `action-str` from `ext` (single source of truth).
     For top-level routes (`dashboard`, `sitemap`), pass empty `kind-str`."
    (let ((target-name
            (if (eff:str-blank? kind-str)
                (eff:cat "cms:" action-str)
                (eff:cat "cms:" kind-str ":" action-str))))
      (match (eff:find-key cms-route-name target-name (.routes ext))
        ((Some r) (Ok (cms-route-pattern r)))
        ((None)   (Err (CmsNotFound (eff:cat "cms-route-path: unknown CMS route " target-name)))))))

  (declare cms-route-path-with-id (CmsExtensionSpec * String * String * String -> (Result CmsError String)))
  (define (cms-route-path-with-id ext kind-str action-str record-id)
    "Resolve a managed `{id}` CMS route path and substitute RFC 3986 percent-encoded `record-id`."
    (if (eff:str-blank? record-id)
        (Err (CmsInvalidArg "cms-route-path-with-id: record-id must not be empty"))
        (do
          (pattern <- (cms-route-path ext kind-str action-str))
          (encoded-id <- (match (lisp (-> (Result I32 String)) (record-id)
                                  (rt:ffi-result (ffi:server-encode-url-part :segment record-id :capacity 0)))
                           ((Ok enc) (Ok enc))
                           ((Err st) (Err (cms-error-from-status st "cms-route-path-with-id")))))
          (match (lisp (-> (Result String String)) (pattern encoded-id)
                   (cl:let ((pos (cl:search "{id}" pattern)))
                     (cl:if pos
                            (rt:make-result-ok
                             (cl:concatenate 'cl:string
                                             (cl:subseq pattern 0 pos)
                                             encoded-id
                                             (cl:subseq pattern (cl:+ pos 4))))
                            (rt:make-result-err pattern))))
            ((Ok replaced) (Ok replaced))
            ((Err pat)     (Err (CmsInvalidArg
                                 (eff:cat "cms-route-path-with-id: route pattern has no {id} placeholder: "
                                          pat))))))))

  (declare with-store-worker
           ((eff:HasCms :r) (CmsStoreCapability :r)
            => eff:FiberScheduler * eff:RawVal * CmsExtensionSpec * (eff:Effect :r CmsError :a)
            -> (eff:Effect :r CmsError :a)))
  (define (with-store-worker sched budget ext body)
    "Bracket `with-capability-worker` with budget-derived `:event-ring-capacity` and standard `CmsStoreCapability` dispatch."
    (do
      (qcap <- (eff:eff-from-result (cms-budget-queue-capacity budget)))
      (with-capability-worker
       sched qcap
       (fn (cap-ev)
         (cms-dispatch-store-capability
          (fn (kind)
            (map cms-resource-default-page-size (cms-extension-resource ext kind)))
          cap-ev))
       body)))

  (declare with-cms-worker
           ((eff:HasCms :r) (CmsStoreCapability :r) (CmsMediaCapability :r)
            => eff:FiberScheduler * eff:RawVal * CmsExtensionSpec * (eff:Effect :r CmsError :a)
            -> (eff:Effect :r CmsError :a)))
  (define (with-cms-worker sched budget ext body)
    "Bracket `with-capability-worker` servicing BOTH `CmsStoreCapability` AND `CmsMediaCapability`."
    (do
      (qcap <- (eff:eff-from-result (cms-budget-queue-capacity budget)))
      (with-capability-worker
       sched qcap
       (fn (cap-ev)
         (cms-dispatch-cms-capability
          (fn (kind)
            (map cms-resource-default-page-size (cms-extension-resource ext kind)))
          cap-ev))
       body)))

  ;; First-class store callback bundle for live MER CMS HTTP routes ------------

  (define-struct (CmsStoreHandlers :r)
    "Live store operations bound by `(:includes (:module cms:mer-extension ... :store ...))`."
    (list-fn    (CmsListQuery    -> (eff:Effect :r CmsError CmsListResult)))
    (detail-fn  (CmsDetailQuery  -> (eff:Effect :r CmsError CmsDetailResult)))
    (command-fn (CmsCommandInput -> (eff:Effect :r CmsError CmsCommandResult))))

  (declare cms-store-handlers-list ((CmsStoreHandlers :r) -> (CmsListQuery -> (eff:Effect :r CmsError CmsListResult))))
  (define (cms-store-handlers-list h) (.list-fn h))

  (declare cms-store-handlers-detail ((CmsStoreHandlers :r) -> (CmsDetailQuery -> (eff:Effect :r CmsError CmsDetailResult))))
  (define (cms-store-handlers-detail h) (.detail-fn h))

  (declare cms-store-handlers-command ((CmsStoreHandlers :r) -> (CmsCommandInput -> (eff:Effect :r CmsError CmsCommandResult))))
  (define (cms-store-handlers-command h) (.command-fn h))

  (declare capability-store-handlers ((CmsStoreCapability :r) => Void -> (CmsStoreHandlers :r)))
  (define (capability-store-handlers)
    "Lift a `(CmsStoreCapability :r)` instance into `CmsStoreHandlers :r` for live MER route mounting."
    (CmsStoreHandlers cms-query-list cms-query-detail cms-execute-command)))

(rt:defmacro! store-handlers (cl:&key ((:list list-fn) cl:nil)
                                      ((:detail detail-fn) cl:nil)
                                      ((:command command-fn) cl:nil))
  "Clojure/Malli builder for `CmsStoreHandlers`:
     (cms:store-handlers :list my-list-fn :detail my-detail-fn :command my-command-fn)"
  (cl:unless (cl:and list-fn detail-fn command-fn)
    (cl:error "cms:store-handlers requires :list, :detail, and :command"))
  `(CmsStoreHandlers ,list-fn ,detail-fn ,command-fn))
