;;;; examples_cl/mer_traversal_cms/migrations.lisp
;;;;
;;;; Compile-time Turso-verified reversible MVCC migrations (`cms_nodes` and
;;;; `cms_revisions`, matching `examples/mer_traversal_cms/cms/db.mojo` verbatim)
;;;; and compile-time-verified Vite manifest (`public/static/manifest.json`).

(cl:in-package #:mer-traversal-cms)

(def-migrations *cms-migrations*
  (1 :create-cms-nodes
     (:create-table :cms-nodes
       (:id          :integer :pk :autoincrement)
       (:parent-id   :integer :references (:cms-nodes :id) :on-delete :cascade)
       (:slug        :text    :not-null)
       (:kind        :text    :not-null :check (:in :kind ("folder" "page")))
       (:title       :text    :not-null)
       (:summary     :text    :not-null :default "")
       (:body-md     :text    :not-null :default "")
       (:acl-preset  :text    :not-null :default "public"
                              :check (:in :acl-preset ("public" "members" "admin_only")))
       (:published   :integer :not-null :default 1)
       (:current-rev :integer :not-null :default 1)
       (:author      :text    :not-null :default "system")
       (:updated-at  :text    :not-null :default :current-timestamp)
       (:unique (:parent-id :slug))))
  (2 :create-cms-revisions
     (:create-table :cms-revisions
       (:id         :integer :pk :autoincrement)
       (:node-id    :integer :not-null :references (:cms-nodes :id) :on-delete :cascade)
       (:rev-num    :integer :not-null)
       (:title      :text    :not-null)
       (:body-md    :text    :not-null)
       (:author     :text    :not-null)
       (:note       :text    :not-null :default "")
       (:created-at :text    :not-null :default :current-timestamp)
       (:unique (:node-id :rev-num)))))

(web:def-vite-manifest *cms-vite*
  :dir        "public/static/"
  :system     :mer-traversal-cms
  :url-prefix "/static")
