;;;; cl/effect_cms/capabilities.lisp
;;;;
;;;; Database-agnostic consumer capability typeclasses (`CmsStoreCapability :r`,
;;;; `CmsMediaCapability :r`), first-imposition instance macros (`def-cms-store`,
;;;; `def-cms-media`), and typed DTOs + Clojure/Malli keyword builders.
;;;; Omitting an instance fails statically with Coalton `TC-ERROR: Unknown instance`
;;;; (Negative Proof #19).

(in-package #:effect-cms)

;; Typed consumer store & media DTOs -------------------------------------------

(eff:def-record CmsListQuery (:prefix cms-list-query)
  (:kind      :string)
  (:locale    :string)
  (:page      :u32)
  (:page-size :u32)
  (:search    :string)
  (:filters   (:list (:tuple :string :string))))

(eff:def-record CmsListRow (:prefix cms-list-row :json cl:t)
  (:id         :string)
  (:title      :string)
  (:slug       :string)
  (:summary    :string)
  (:status     :string)
  (:updated-at :string))

(eff:def-record CmsListResult (:prefix cms-list-result :json cl:t)
  (:items       (:list CmsListRow))
  (:total-count :u64)
  (:page        :u32)
  (:page-size   :u32))

(eff:def-record CmsDetailQuery (:prefix cms-detail-query)
  (:kind      :string)
  (:record-id :string)
  (:locale    :string))

(eff:def-record CmsDetailField (:prefix cms-detail-field :json cl:t)
  (:key   :string)
  (:label :string)
  (:value :string))

(eff:def-record CmsDetailResult (:prefix cms-detail-result :json cl:t)
  (:id     :string)
  (:title  :string)
  (:slug   :string)
  (:status :string)
  (:fields (:list CmsDetailField)))

(eff:def-record CmsCommandInput (:prefix cms-command)
  (:kind      :string)
  (:action    :string)
  (:record-id (:opt :string))
  (:locale    :string)
  (:payload   :octets))

(eff:def-record CmsCommandResult (:prefix cms-command-result)
  (:record-id     :string)
  (:redirect-path :string)
  (:payload       :octets))

(eff:def-record CmsMediaQuery (:prefix cms-media-query)
  (:asset-id :string)
  (:variant  :string))

(eff:def-record CmsMediaAsset (:prefix cms-media-asset)
  (:id           :string)
  (:url          :string)
  (:content-type :string)
  (:alt-text     :string)
  (:byte-size    :u64))

;; Data-driven Clojure/Malli keyword builders ----------------------------------

(rt:defmacro! list-row (cl:&key ((:id id-arg) cl:nil) title slug (summary "") status (updated-at ""))
  "Data-driven Clojure/Malli builder for `CmsListRow`:
     (cms:list-row :id \"a1\" :title \"Hello\" :slug \"hello\" :summary \"...\" :status :published :updated-at ts)"
  (cl:unless (cl:and id-arg title slug status)
    (cl:error "cms:list-row requires :id, :title, :slug, and :status"))
  `(CmsListRow ,id-arg ,title ,slug ,summary ,(%cms-kw-str status) ,updated-at))

(rt:defmacro! list-result (cl:&key (items cl:nil items-p)
                                   (query cl:nil)
                                   (total cl:nil total-p)
                                   (page cl:nil)
                                   (page-size cl:nil))
  "Data-driven Clojure/Malli builder for `CmsListResult`.
   Automatically computes `:total (eff:list-count-u64 items)` and copies `:page`/`:page-size`
   from `:query` when given:
     (cms:list-result :items rows :query q)
     (cms:list-result :items rows :total 42 :page 1 :page-size 20)"
  (cl:unless items-p
    (cl:error "cms:list-result requires :items"))
  (cl:unless (cl:or query (cl:and page page-size))
    (cl:error "cms:list-result requires :query or explicit :page and :page-size (zero magic defaults)"))
  (cl:let* ((need-q    (cl:and query (cl:not (cl:and page page-size))))
            (binds     (cl:append (cl:unless total-p (cl:list `(,g!items ,items)))
                                  (cl:when need-q (cl:list `(,g!query ,query)))))
            (items-ref (cl:if total-p items g!items))
            (tot-ref   (cl:if total-p total `(eff:list-count-u64 ,g!items)))
            (page-ref  (cl:or page `(cms-list-query-page ,g!query)))
            (ps-ref    (cl:or page-size `(cms-list-query-page-size ,g!query))))
    (cl:if binds
           `(coalton:let ,binds
              (CmsListResult ,items-ref ,tot-ref ,page-ref ,ps-ref))
           `(CmsListResult ,items-ref ,tot-ref ,page-ref ,ps-ref))))

(rt:defmacro! detail-result (cl:&key ((:id id-arg) cl:nil) title slug status (fields 'coalton:Nil))
  "Data-driven Clojure/Malli builder for `CmsDetailResult`:
     (cms:detail-result :id id :title title :slug slug :status :published
                        :fields (cms:detail-fields (:body \"Body\" body)))"
  (cl:unless (cl:and id-arg title slug status)
    (cl:error "cms:detail-result requires :id, :title, :slug, and :status"))
  (cl:let ((fields-expr
             (cl:cond
               ((cl:or (cl:null fields) (cl:eq fields 'coalton:Nil)) 'coalton:Nil)
               ((cl:and (cl:consp fields) (cl:consp (cl:first fields)) (cl:keywordp (cl:caar fields)))
                `(detail-fields ,@fields))
               (cl:t fields))))
    `(CmsDetailResult ,id-arg ,title ,slug ,(%cms-kw-str status) ,fields-expr)))

(rt:defmacro! command-result (cl:&key record-id redirect-path (payload '(eff:octets-empty)))
  "Data-driven Clojure/Malli builder for `CmsCommandResult` (defaulting `:payload (eff:octets-empty)`):
     (cms:command-result :record-id id :redirect-path \"/admin/cms/articles\")"
  (cl:unless (cl:and record-id redirect-path)
    (cl:error "cms:command-result requires :record-id and :redirect-path"))
  `(CmsCommandResult ,record-id ,redirect-path ,payload))

(rt:defmacro! media-asset (cl:&key ((:id id-arg) cl:nil) url content-type (alt-text "") byte-size)
  "Data-driven Clojure/Malli builder for `CmsMediaAsset` (accepting keyword `:content-type :text/css`):
     (cms:media-asset :id id :url url :content-type :image/webp :alt-text \"Hero\" :byte-size sz)"
  (cl:unless (cl:and id-arg url content-type byte-size)
    (cl:error "cms:media-asset requires :id, :url, :content-type, and :byte-size"))
  `(CmsMediaAsset ,id-arg ,url ,(%cms-kw-str content-type) ,alt-text ,byte-size))

;; First-imposition `CmsStoreCapability` & `CmsMediaCapability` macros ---------

(rt:defmacro! def-cms-store (env-type cl:&body clauses)
  "First-imposition declaration of `(CmsStoreCapability ENV-TYPE)`:
     (cms:def-cms-store AppEnv
       (:list (q) ...)
       (:detail (q) ...)
       (:command (cmd) ...))"
  (cl:let ((list-def cl:nil) (detail-def cl:nil) (cmd-def cl:nil))
    (cl:labels ((compile-clause (method-sym clause)
                  (cl:let ((rest (cl:cdr clause)))
                    (cl:cond
                      ((cl:and (cl:= (cl:length rest) 1) (cl:not (cl:consp (cl:first rest))))
                       `(coalton:define ,method-sym ,(cl:first rest)))
                      ((cl:and (cl:>= (cl:length rest) 2) (cl:consp (cl:first rest)) (cl:= (cl:length (cl:first rest)) 1))
                       `(coalton:define (,method-sym ,(cl:caar rest)) ,@(cl:cdr rest)))
                      (cl:t
                       (cl:error "def-cms-store ~S clause ~S expects `(key (arg) body...)` or `(key fn)`"
                                 env-type clause))))))
      (cl:dolist (cl clauses)
        (cl:unless (cl:consp cl)
          (cl:error "def-cms-store ~S expects (:list ...), (:detail ...), (:command ...) clauses, got ~S"
                    env-type cl))
        (cl:case (cl:first cl)
          (:list    (cl:setf list-def   (compile-clause 'cms-query-list cl)))
          (:detail  (cl:setf detail-def (compile-clause 'cms-query-detail cl)))
          (:command (cl:setf cmd-def    (compile-clause 'cms-execute-command cl)))
          (cl:otherwise
           (cl:error "Unknown def-cms-store clause ~S (expected :list, :detail, :command)" (cl:first cl)))))
      (cl:unless (cl:and list-def detail-def cmd-def)
        (cl:error "def-cms-store ~S requires all three clauses: :list, :detail, and :command" env-type))
      `(coalton:coalton-toplevel
         (coalton:define-instance (CmsStoreCapability ,env-type)
           ,list-def
           ,detail-def
           ,cmd-def)))))

(rt:defmacro! def-cms-media (env-type cl:&body body)
  "First-imposition declaration of `(CmsMediaCapability ENV-TYPE)`:
     (cms:def-cms-media AppEnv (:resolve (q) ...))
     (cms:def-cms-media AppEnv (q) ...)"
  (cl:let ((def-form
             (cl:cond
               ((cl:and (cl:= (cl:length body) 1)
                        (cl:consp (cl:first body))
                        (cl:eq (cl:caar body) :resolve))
                (cl:let ((rest (cl:cdar body)))
                  (cl:if (cl:and (cl:= (cl:length rest) 1) (cl:not (cl:consp (cl:first rest))))
                         `(coalton:define cms-media-resolve ,(cl:first rest))
                         `(coalton:define (cms-media-resolve ,(cl:caar rest)) ,@(cl:cdr rest)))))
               ((cl:and (cl:>= (cl:length body) 2)
                        (cl:consp (cl:first body))
                        (cl:= (cl:length (cl:first body)) 1))
                `(coalton:define (cms-media-resolve ,(cl:caar body)) ,@(cl:cdr body)))
               (cl:t
                (cl:error "def-cms-media ~S expects `(:resolve (q) body...)` or `(q) body...`, got ~S"
                          env-type body)))))
    `(coalton:coalton-toplevel
       (coalton:define-instance (CmsMediaCapability ,env-type)
         ,def-form))))

(coalton-toplevel

  ;; Validated DTO constructors & payload helpers ------------------------------

  (declare %make-cms-list-query (String * String * U32 * U32 * String * (List (Tuple String String)) -> (Result CmsError CmsListQuery)))
  (define (%make-cms-list-query kind locale page page-size search filters)
    (cond
      ((eff:str-blank? kind) (Err (CmsInvalidArg "cms-list-query: resource kind must not be empty")))
      ((== page 0)           (Err (CmsInvalidArg "cms-list-query: page must be >= 1")))
      ((== page-size 0)      (Err (CmsInvalidArg "cms-list-query: page-size must be >= 1")))
      (True                  (Ok (CmsListQuery kind locale page page-size search filters)))))

  (declare cms-list-query-filter (CmsListQuery * String -> (Optional String)))
  (define (cms-list-query-filter q key)
    "Look up an active filter value by filter key on `CmsListQuery`."
    (map snd (eff:find-key fst key (cms-list-query-filters q))))

  (declare make-cms-detail-query (String * String * String -> (Result CmsError CmsDetailQuery)))
  (define (make-cms-detail-query kind record-id locale)
    (cond
      ((eff:str-blank? kind)      (Err (CmsInvalidArg "cms-detail-query: resource kind must not be empty")))
      ((eff:str-blank? record-id) (Err (CmsInvalidArg "cms-detail-query: record-id must not be empty")))
      (True                       (Ok (CmsDetailQuery kind record-id locale)))))

  (declare make-cms-command-input (String * String * (Optional String) * String * eff:Octets -> (Result CmsError CmsCommandInput)))
  (define (make-cms-command-input kind action record-id locale payload)
    (cond
      ((eff:str-blank? kind)   (Err (CmsInvalidArg "cms-command-input: resource kind must not be empty")))
      ((eff:str-blank? action) (Err (CmsInvalidArg "cms-command-input: action must not be empty")))
      (True                    (Ok (CmsCommandInput kind action record-id locale payload)))))

  (declare command-payload-or (CmsCommandInput * String -> String))
  (define (command-payload-or cmd fallback)
    "Decode UTF-8 payload of `cmd`, returning `fallback` when empty or invalid UTF-8."
    (eff:octets->non-empty-string-or (cms-command-payload cmd) fallback))

  (declare make-cms-media-query (String * String -> (Result CmsError CmsMediaQuery)))
  (define (make-cms-media-query asset-id variant)
    (if (eff:str-blank? asset-id)
        (Err (CmsInvalidArg "cms-media-query: asset-id must not be empty"))
        (Ok (CmsMediaQuery asset-id variant))))

  ;; Consumer capability typeclasses (Negative Proof #19) ----------------------

  (define-class (CmsStoreCapability :r)
    (cms-query-list (CmsListQuery -> (eff:Effect :r CmsError CmsListResult)))
    (cms-query-detail (CmsDetailQuery -> (eff:Effect :r CmsError CmsDetailResult)))
    (cms-execute-command (CmsCommandInput -> (eff:Effect :r CmsError CmsCommandResult))))

  (define-class (CmsMediaCapability :r)
    (cms-media-resolve (CmsMediaQuery -> (eff:Effect :r CmsError CmsMediaAsset))))

  ;; `ToJsonValue` instances for consumer DTOs ---------------------------------

  (define-instance (ToJsonValue CmsListRow)
    (define (to-json-value row)
      (eff:JsonObject
       (make-list
        (Tuple "id"         (eff:JsonString (cms-list-row-id row)))
        (Tuple "title"      (eff:JsonString (cms-list-row-title row)))
        (Tuple "slug"       (eff:JsonString (cms-list-row-slug row)))
        (Tuple "summary"    (eff:JsonString (cms-list-row-summary row)))
        (Tuple "status"     (eff:JsonString (cms-list-row-status row)))
        (Tuple "updated_at" (eff:JsonString (cms-list-row-updated-at row)))))))

  (define-instance (ToJsonValue CmsListResult)
    (define (to-json-value res)
      (eff:JsonObject
       (make-list
        (Tuple "items"       (to-json-value (cms-list-result-items res)))
        (Tuple "total_count" (to-json-value (cms-list-result-total-count res)))
        (Tuple "page"        (to-json-value (cms-list-result-page res)))
        (Tuple "page_size"   (to-json-value (cms-list-result-page-size res)))))))

  (define-instance (ToJsonValue CmsDetailField)
    (define (to-json-value f)
      (eff:JsonObject
       (make-list
        (Tuple "key"   (eff:JsonString (cms-detail-field-key f)))
        (Tuple "label" (eff:JsonString (cms-detail-field-label f)))
        (Tuple "value" (eff:JsonString (cms-detail-field-value f)))))))

  (define-instance (ToJsonValue CmsDetailResult)
    (define (to-json-value d)
      (eff:JsonObject
       (make-list
        (Tuple "id"     (eff:JsonString (cms-detail-result-id d)))
        (Tuple "title"  (eff:JsonString (cms-detail-result-title d)))
        (Tuple "slug"   (eff:JsonString (cms-detail-result-slug d)))
        (Tuple "status" (eff:JsonString (cms-detail-result-status d)))
        (Tuple "fields" (to-json-value (cms-detail-result-fields d)))))))

  (define-instance (ToJsonValue CmsMediaAsset)
    (define (to-json-value a)
      (eff:JsonObject
       (make-list
        (Tuple "id"           (eff:JsonString (cms-media-asset-id a)))
        (Tuple "url"          (eff:JsonString (cms-media-asset-url a)))
        (Tuple "content_type" (eff:JsonString (cms-media-asset-content-type a)))
        (Tuple "alt_text"     (eff:JsonString (cms-media-asset-alt-text a)))
        (Tuple "byte_size"    (to-json-value (cms-media-asset-byte-size a))))))))
