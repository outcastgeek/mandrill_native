;;;; examples_cl/mer_traversal_cms/cms-admin.lisp
;;;;
;;;; Live `effect-cms:mer-extension` (`/admin/cms`) wired directly to the Turso MVCC
;;;; `cms_nodes` + `cms_revisions` tables via `with-cms-tx`, with declarative per-field
;;;; `@ui-sdk/web` `:form` widget selection (`:text`, `:select`, `:textarea`, `:checkbox`),
;;;; filters, detail metadata sections, public `<sitemapindex>`, and live `identity_rs` RBAC.

(cl:in-package #:mer-traversal-cms)

;;; Malli Input Schema for `/admin/cms/pages` Create / Update Forms -----------

(def-schema CmsAdminPageInput
  (:map
    (:title      (:string :trim t :default ""))
    (:slug       (:string :trim t :default ""))
    (:kind       (:string :trim t :default "page"))
    (:acl-preset (:string :trim t :default "public"))
    (:summary    (:string :trim t :default ""))
    (:body-md    (:string :default ""))
    (:published  (:string :trim t :default ""))))

;;; Declarative `contentmgmt2` Resource & Extension Spec (`cms-admin-ext`) ----

(def-fn cms-admin-ext (-> (Result cms:CmsError cms:CmsExtensionSpec))
  (do
    (pages <- (cms:cms-resource
               :kind              :pages
               :singular          "Wiki Page"
               :plural            "Wiki Pages"
               :permission-prefix :cms/pages
               :page-size         20
               :flags             (:public-seo)
               :list              (:layout :results)
               :detail            (:sections
                                   ((:key :meta :title "Metadata"
                                     :fields ((:key :kind       :label "Kind")
                                              (:key :acl_preset :label "Access Policy")
                                              (:key :summary    :label "Summary")
                                              (:key :author     :label "Author")
                                              (:key :revision   :label "Revision")))))
               :filters           ((:key :acl_preset :param "acl" :mode :single :label "Access Policy"
                                    :allowed ("public" "members" "admin_only")
                                    :options ((:value "public"     :label "Public")
                                              (:value "members"    :label "Members")
                                              (:value "admin_only" :label "Admin only"))))
               :actions           ("create" "update" "delete")
               :seo               (:page-type :article :indexable-list True :indexable-detail True)
               :sitemap           (:enabled True :route-name "/sitemap-pages.xml"
                                   :change-frequency :weekly :priority 0.8)
               :form
               ((:section :identity :title "Page Identity"
                  (:field :title      :widget :text   :label "Title" :required True :placeholder "Page title")
                  (:field :slug       :widget :text   :label "Slug"  :required True :placeholder "url-slug")
                  (:field :kind       :widget :select :label "Kind"  :default "page"
                          :options (("page" "Page") ("folder" "Folder")))
                  (:field :acl_preset :widget :select :label "Access Policy" :default "public"
                          :options (("public" "Public") ("members" "Members") ("admin_only" "Admin only"))))
                (:section :content :title "Content"
                  (:field :summary   :widget :textarea :label "Summary" :rows 3)
                  (:field :body_md   :widget :textarea :label "Markdown Body" :rows 8)
                  (:field :published :widget :checkbox :label "Published" :default "1")))))
    (cms:mer-extension (mer:route-pattern "cms:dashboard") (singleton pages))))

;;; Live Turso MVCC `CmsStoreHandlers` Backing `/admin/cms/pages` -------------

(def-fn %cms-admin-find-node ((raw-id :string) (nodes (:list CmsNode)) -> (:opt CmsNode))
  (match (parse-i64 raw-id)
    ((Some nid) (find-node-by-id nid nodes))
    ((None)     (find-by (fn (n) (== (.slug n) raw-id)) nodes))))

(def-fn %cms-admin-parse-pub ((raw :string) (fallback :i64) -> :i64)
  (let ((t (str:downcase (str-trim raw))))
    (cond
      ((str-empty? t) fallback)
      ((or (== t "1") (== t "true") (== t "on")) 1)
      (True 0))))

(def-fn %cms-admin-decode-input ((cmd cms:CmsCommandInput) -> (Result cms:CmsError CmsAdminPageInput))
  (let ((params (ring:parse-form-params "application/x-www-form-urlencoded"
                                        (cms:cms-command-payload cmd))))
    (match (eff:params-decode CmsAdminPageInput-schema params)
      ((Ok inp) (Ok inp))
      ((Err se) (Err (cms:CmsInvalidArg (eff:schema-error-first-message se)))))))

(def-fn %cms-admin-list ((q cms:CmsListQuery) -> (Effect MerEnv cms:CmsError cms:CmsListResult))
  (let ((search-str (str-trim (cms:cms-list-query-search q)))
        (acl-filter (cms:cms-list-query-filter q "acl_preset")))
    (do
      (nodes <- (with-cms-tx
                 (fn (tx)
                   (if (non-empty? search-str)
                       (sql:tx-query tx search-nodes :pat (cat "%" search-str "%"))
                       (sql:tx-query tx all-nodes)))))
      (let filtered =
        (match acl-filter
          ((Some acl-val) (filter (fn (n) (== (.acl-preset n) acl-val)) nodes))
          ((None)         nodes)))
      (let rows =
        (map (fn (n)
               (cms:list-row :id         (i64->string (.id n))
                             :title      (.title n)
                             :slug       (.slug n)
                             :summary    (.summary n)
                             :status     (if (node-published? n) "published" "draft")
                             :updated-at (.updated-at n)))
             filtered))
      (eff:eff-succeed (cms:list-result :items rows :query q)))))

(def-fn %cms-admin-detail ((q cms:CmsDetailQuery) -> (Effect MerEnv cms:CmsError cms:CmsDetailResult))
  (do
    (nodes <- (with-cms-tx (fn (tx) (sql:tx-query tx all-nodes))))
    (match (%cms-admin-find-node (cms:cms-detail-query-record-id q) nodes)
      ((None) (eff:eff-fail (cms:CmsNotFound "Wiki page not found")))
      ((Some n)
       (eff:eff-succeed
        (cms:detail-result
         :id     (i64->string (.id n))
         :title  (.title n)
         :slug   (.slug n)
         :status (if (node-published? n) "published" "draft")
         :fields (cms:detail-fields
                  (:slug       "Slug"          (.slug n))
                  (:kind       "Kind"          (.kind n))
                  (:acl_preset "Access Policy" (.acl-preset n))
                  (:summary    "Summary"       (.summary n))
                  (:body_md    "Markdown Body" (.body-md n))
                  (:published  "Published"     (if (node-published? n) "1" "0"))
                  (:author     "Author"        (.author n))
                  (:revision   "Revision"      (i64->string (.current-rev n))))))))))

(def-fn %cms-admin-create ((cmd cms:CmsCommandInput) -> (Effect MerEnv cms:CmsError cms:CmsCommandResult))
  (do
    (inp <- (eff:eff-from-result (%cms-admin-decode-input cmd)))
    (let title = (.title inp))
    (let slug  = (.slug inp))
    (let kind  = (if (non-empty? (.kind inp)) (.kind inp) "page"))
    (let acl   = (if (non-empty? (.acl-preset inp)) (.acl-preset inp) "public"))
    (eff:require (non-empty? title)       (cms:CmsInvalidArg "Title is required"))
    (eff:require (valid-slug? slug)       (cms:CmsInvalidArg "Valid slug is required"))
    (eff:require (valid-kind? kind)       (cms:CmsInvalidArg "Invalid kind"))
    (eff:require (valid-acl-preset? acl)  (cms:CmsInvalidArg "Invalid acl_preset"))
    (nodes <- (with-cms-tx (fn (tx) (sql:tx-query tx all-nodes))))
    (eff:require (opt-none? (find-child-by-slug 0 slug nodes))
                 (cms:CmsConflict "Duplicate page slug"))
    (let summary = (if (non-empty? (.summary inp)) (.summary inp) title))
    (let body-md = (if (non-empty? (.body-md inp)) (.body-md inp) (cat "# " title cms-nl2 "Created via Admin CMS.")))
    (let pub-i64 = (%cms-admin-parse-pub (.published inp) 1))
    (_ <- (with-cms-tx
           (fn (tx)
             (do
               (sql:tx-exec tx insert-node
                            :parent-id None :slug slug :kind kind
                            :title title :summary summary :body-md body-md
                            :acl-preset acl :published pub-i64 :author "cms-admin")
               (sql:tx-exec tx insert-rev-root-slug
                            :title title :body-md body-md :author "cms-admin"
                            :note "Created via /admin/cms" :slug slug)
               (eff:eff-unit)))))
    (eff:eff-succeed
     (cms:command-result :record-id slug
                         :redirect-path (cat (mer:route-pattern "cms:dashboard") "/pages")))))

(def-fn %cms-admin-update ((cmd cms:CmsCommandInput) -> (Effect MerEnv cms:CmsError cms:CmsCommandResult))
  (do
    (rid   <- (eff:eff-from-optional (fn () (cms:CmsInvalidArg "Missing page id")) (cms:cms-command-record-id cmd)))
    (inp   <- (eff:eff-from-result (%cms-admin-decode-input cmd)))
    (nodes <- (with-cms-tx (fn (tx) (sql:tx-query tx all-nodes))))
    (node  <- (eff:eff-from-optional (fn () (cms:CmsNotFound "Wiki page not found"))
                                     (%cms-admin-find-node rid nodes)))
    (let title    = (if (non-empty? (.title inp)) (.title inp) (.title node)))
    (let acl      = (if (non-empty? (.acl-preset inp)) (.acl-preset inp) (.acl-preset node)))
    (eff:require (valid-acl-preset? acl) (cms:CmsInvalidArg "Invalid acl_preset"))
    (let summary  = (if (non-empty? (.summary inp)) (.summary inp) (.summary node)))
    (let body-md  = (if (non-empty? (.body-md inp)) (.body-md inp) (.body-md node)))
    (let pub-i64  = (%cms-admin-parse-pub (.published inp) (.published node)))
    (let next-rev = (+ (.current-rev node) 1))
    (_ <- (with-cms-tx
           (fn (tx)
             (do
               (sql:tx-exec tx update-node
                            :title title :summary summary :body-md body-md
                            :acl-preset acl :published pub-i64 :current-rev next-rev
                            :author "cms-admin" :id (.id node))
               (sql:tx-exec tx insert-rev
                            :node-id (.id node) :rev-num next-rev :title title
                            :body-md body-md :author "cms-admin" :note "Updated via /admin/cms")
               (eff:eff-unit)))))
    (eff:eff-succeed
     (cms:command-result :record-id (i64->string (.id node))
                         :redirect-path (cat (mer:route-pattern "cms:dashboard") "/pages/" (i64->string (.id node)))))))

(def-fn %cms-admin-delete ((cmd cms:CmsCommandInput) -> (Effect MerEnv cms:CmsError cms:CmsCommandResult))
  (do
    (rid   <- (eff:eff-from-optional (fn () (cms:CmsInvalidArg "Missing page id")) (cms:cms-command-record-id cmd)))
    (nodes <- (with-cms-tx (fn (tx) (sql:tx-query tx all-nodes))))
    (node  <- (eff:eff-from-optional (fn () (cms:CmsNotFound "Wiki page not found"))
                                     (%cms-admin-find-node rid nodes)))
    (let ids = (collect-subtree-postorder (.id node) nodes))
    (_ <- (with-cms-tx
           (fn (tx)
             (eff:eff-void
              (eff:eff-for-each ids
                (fn (nid)
                  (do
                    (sql:tx-exec tx delete-revs :node-id nid)
                    (sql:tx-exec tx delete-node :id nid)
                    (eff:eff-unit))))))))
    (eff:eff-succeed
     (cms:command-result :record-id (i64->string (.id node))
                         :redirect-path (cat (mer:route-pattern "cms:dashboard") "/pages")))))

(def-fn cms-admin-store (-> (cms:CmsStoreHandlers MerEnv))
  (cms:store-handlers
   :list    %cms-admin-list
   :detail  %cms-admin-detail
   :command (fn (cmd)
              (match (cms:cms-command-action cmd)
                ("create" (%cms-admin-create cmd))
                ("update" (%cms-admin-update cmd))
                ("delete" (%cms-admin-delete cmd))
                (other    (eff:eff-fail (cms:CmsInvalidArg (cat "Unknown CMS action: " other))))))))
