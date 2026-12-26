;;;; examples_cl/mer_traversal_cms/domain.lisp
;;;;
;;;; Domain models (`CmsNode`, `CmsRevision`, `CmsRecentRev`, `CmsPageJson`,
;;;; `CmsSearchHitJson`, `CmsSearchJson`, `CmsContext`), compile-time Turso-verified
;;;; SQL queries, pure tree/path/VHM/ACL/validation helpers, and idempotent starter
;;;; seeding (`seed-cms-data!`) — ZERO `(lisp ...)`, ZERO hardcoded JSON strings.

(cl:in-package #:mer-traversal-cms)

;;; Constants & Demo Seed Credentials -----------------------------------------

(eff:def-const cms-site-name               :string "Mer Traversal CMS")
(eff:def-const cms-nl                      :string "
")
(eff:def-const cms-nl2                     :string "

")
(eff:def-const cms-max-slug-bytes          :ufix   64)
(eff:def-const cms-dashboard-recent-limit  :i64    6)
(eff:def-const cms-stream-feed-limit       :i64    10)
(eff:def-const cms-demo-viewer-user        :string "viewer")
(eff:def-const cms-demo-viewer-pass        :string "Viewer-Demo-1!")
(eff:def-const cms-demo-editor-user        :string "editor")
(eff:def-const cms-demo-editor-pass        :string "Editor-Demo-1!")
(eff:def-const cms-demo-admin-user         :string "admin")
(eff:def-const cms-demo-admin-pass         :string "Admin-Demo-1!")
(eff:def-const cms-default-signing-key     :string "mer-traversal-cms-demo-signing-key-32bytes")

;;; Typed Domain Records & JSON Codecs ----------------------------------------

(def-record CmsNode (:derive (:eq :sql))
  (:id          :i64)
  (:parent-id   (:opt :i64))
  (:slug        :string)
  (:kind        :string)
  (:title       :string)
  (:summary     :string)
  (:body-md     :string)
  (:acl-preset  :string)
  (:published   :i64)
  (:current-rev :i64)
  (:author      :string)
  (:updated-at  :string))

(def-record CmsRevision (:derive (:eq :sql))
  (:id         :i64)
  (:node-id    :i64)
  (:rev-num    :i64)
  (:title      :string)
  (:body-md    :string)
  (:author     :string)
  (:note       :string)
  (:created-at :string))

(def-record CmsRecentRevRow (:derive (:eq :sql))
  (:node-id    :i64)
  (:slug       :string)
  (:node-title :string)
  (:rev-num    :i64)
  (:author     :string)
  (:note       :string)
  (:created-at :string))

(def-record CmsRecentRev (:derive (:eq))
  (:node-id    :i64)
  (:slug       :string)
  (:node-title :string)
  (:node-path  :string)
  (:rev-num    :i64)
  (:author     :string)
  (:note       :string)
  (:created-at :string))

(def-record CmsSearchHit (:derive (:eq))
  (:node CmsNode)
  (:path :string))

(def-record CmsSearchHitJson (:derive (:eq :json))
  (:id         :i64)
  (:slug       :string)
  (:path       :string)
  (:kind       :string)
  (:title      :string)
  (:summary    :string)
  (:acl-preset :string)
  (:revision   :i64)
  (:author     :string))

(def-record CmsSearchJson (:derive (:eq :json))
  (:query :string)
  (:total :i64)
  (:items (:list CmsSearchHitJson)))

(def-record CmsPageJson (:derive (:eq :json))
  (:id           :i64)
  (:parent-id    NullableI64)
  (:slug         :string)
  (:path         :string)
  (:kind         :string)
  (:title        :string)
  (:summary      :string)
  (:body-md      :string)
  (:acl-preset   :string)
  (:published    :bool)
  (:revision     :i64)
  (:author       :string)
  (:updated-at   :string)
  (:virtual-root :string)
  (:site-name    :string))

(def-fn node-parent-id ((n CmsNode) -> :i64)
  (opt-or 0 (.parent-id n)))

(def-fn node-published? ((n CmsNode) -> :bool)
  (not (== (.published n) 0)))

(def-fn make-page-json ((n CmsNode) (path :string) (vhm-root :string) (site-name :string) -> CmsPageJson)
  (CmsPageJson (.id n)
               (nullable-i64-from-opt (.parent-id n))
               (.slug n)
               path
               (.kind n)
               (.title n)
               (.summary n)
               (.body-md n)
               (.acl-preset n)
               (node-published? n)
               (.current-rev n)
               (.author n)
               (.updated-at n)
               vhm-root
               site-name))

(def-fn search-hit->json ((h CmsSearchHit) -> CmsSearchHitJson)
  (let ((n (.node h)))
    (CmsSearchHitJson (.id n)
                      (.slug n)
                      (.path h)
                      (.kind n)
                      (.title n)
                      (.summary n)
                      (.acl-preset n)
                      (.current-rev n)
                      (.author n))))

;;; Pyramid Child-to-Root ACL Helpers & `CmsContext` Resource -----------------

(def-fn root-cms-acl (-> (:list mer:AclAce))
  (mer:acl-list
    (:allow :everyone       :view)
    (:allow (:role :editor) :edit)
    (:allow (:role :admin)  :all)))

(def-fn acl-for-preset ((preset :string) -> (:list mer:AclAce))
  (cond
    ((== preset "admin_only")
     (mer:acl-list
       (:allow (:role :admin) :all)
       (:deny  :everyone      :all)))
    ((== preset "members")
     (mer:acl-list
       (:allow :authenticated  :view)
       (:allow (:role :editor) :edit)
       (:allow (:role :admin)  :all)
       (:deny  :everyone       :all)))
    (True Nil)))

(def-fn %cms-node-opt-slug ((node-opt (:opt CmsNode)) -> :string)
  (match node-opt
    ((Some n) (.slug n))
    ((None)   "")))

(def-fn %cms-node-opt-acl ((node-opt (:opt CmsNode)) -> (:list mer:AclAce))
  (match node-opt
    ((Some n) (acl-for-preset (.acl-preset n)))
    ((None)   (root-cms-acl))))

(mer:def-acl-resource CmsContext
  ((:node       (:opt CmsNode))
   (:parent-ctx (:opt CmsContext))
   (:vhm-root   :string))
  :name   (%cms-node-opt-slug (.node self))
  :parent (.parent-ctx self)
  :acl    (%cms-node-opt-acl (.node self)))

(def-fn cms-default-context (-> CmsContext)
  (CmsContext None None ""))

(def-fn cms-root-context-with-vhm ((vhm-root :string) -> CmsContext)
  (CmsContext None None vhm-root))

(def-fn build-cms-context-lineage ((lineage-root-to-child (:list CmsNode)) (vhm-root :string) -> CmsContext)
  (fold (fn (parent-ctx node)
          (CmsContext (Some node) (Some parent-ctx) vhm-root))
        (CmsContext None None vhm-root)
        lineage-root-to-child))

(def-fn %collect-preset-acls-child-to-root ((rev-nodes (:list CmsNode)) -> (:list (:list mer:AclAce)))
  (match rev-nodes
    ((Nil) (singleton (root-cms-acl)))
    ((Cons n rest)
     (let ((preset-acl (acl-for-preset (.acl-preset n))))
       (match preset-acl
         ((Nil) (%collect-preset-acls-child-to-root rest))
         (_     (Cons preset-acl (%collect-preset-acls-child-to-root rest))))))))

(def-fn build-acl-lineage-child-to-root ((lineage-root-to-child (:list CmsNode)) -> (:list (:list mer:AclAce)))
  (%collect-preset-acls-child-to-root (reverse lineage-root-to-child)))

;;; Compile-Time Turso-Verified SQL Queries -----------------------------------

(with-migrations *cms-migrations*
  (def-turso-query all-nodes
    :row CmsNode
    :sql "SELECT id, parent_id, slug, kind, title, summary, body_md, acl_preset, published, current_rev, author, updated_at FROM cms_nodes ORDER BY kind ASC, slug ASC")

  (def-turso-query revisions-for-node
    :params ((:node-id :i64))
    :row    CmsRevision
    :sql    "SELECT id, node_id, rev_num, title, body_md, author, note, created_at FROM cms_revisions WHERE node_id = :node_id ORDER BY rev_num DESC")

  (def-turso-query revision-by-num
    :params ((:node-id :i64) (:rev-num :i64))
    :row    CmsRevision
    :sql    "SELECT id, node_id, rev_num, title, body_md, author, note, created_at FROM cms_revisions WHERE node_id = :node_id AND rev_num = :rev_num LIMIT 1")

  (def-turso-query count-nodes
    :row    :i64
    :select (:count :*)
    :from   :cms-nodes)

  (def-turso-query recent-revs
    :params ((:limit :i64))
    :row    CmsRecentRevRow
    :sql    "SELECT r.node_id, n.slug, n.title, r.rev_num, r.author, r.note, r.created_at FROM cms_revisions r INNER JOIN cms_nodes n ON n.id = r.node_id ORDER BY r.id DESC LIMIT :limit")

  (def-turso-query search-nodes
    :params ((:pat :string))
    :row    CmsNode
    :sql    "SELECT id, parent_id, slug, kind, title, summary, body_md, acl_preset, published, current_rev, author, updated_at FROM cms_nodes WHERE title LIKE :pat OR summary LIKE :pat OR body_md LIKE :pat OR slug LIKE :pat ORDER BY updated_at DESC, id DESC")

  (def-turso-query insert-seed-node
    :params ((:id :i64) (:parent-id (:opt :i64)) (:slug :string) (:kind :string)
             (:title :string) (:summary :string) (:body-md :string)
             (:acl-preset :string) (:author :string))
    :row    :unit
    :sql    "INSERT INTO cms_nodes (id, parent_id, slug, kind, title, summary, body_md, acl_preset, published, current_rev, author, updated_at) VALUES (:id, :parent_id, :slug, :kind, :title, :summary, :body_md, :acl_preset, 1, 1, :author, CURRENT_TIMESTAMP)")

  (def-turso-query insert-node
    :params ((:parent-id (:opt :i64)) (:slug :string) (:kind :string)
             (:title :string) (:summary :string) (:body-md :string)
             (:acl-preset :string) (:published :i64) (:author :string))
    :row    :unit
    :sql    "INSERT INTO cms_nodes (parent_id, slug, kind, title, summary, body_md, acl_preset, published, current_rev, author, updated_at) VALUES (:parent_id, :slug, :kind, :title, :summary, :body_md, :acl_preset, :published, 1, :author, CURRENT_TIMESTAMP)")

  (def-turso-query insert-rev
    :params ((:node-id :i64) (:rev-num :i64) (:title :string)
             (:body-md :string) (:author :string) (:note :string))
    :row    :unit
    :sql    "INSERT INTO cms_revisions (node_id, rev_num, title, body_md, author, note, created_at) VALUES (:node_id, :rev_num, :title, :body_md, :author, :note, CURRENT_TIMESTAMP)")

  (def-turso-query insert-rev-root-slug
    :params ((:title :string) (:body-md :string) (:author :string)
             (:note :string) (:slug :string))
    :row    :unit
    :sql    "INSERT INTO cms_revisions (node_id, rev_num, title, body_md, author, note, created_at) SELECT id, 1, :title, :body_md, :author, :note, CURRENT_TIMESTAMP FROM cms_nodes WHERE parent_id IS NULL AND slug = :slug")

  (def-turso-query insert-rev-child-slug
    :params ((:title :string) (:body-md :string) (:author :string)
             (:note :string) (:parent-id :i64) (:slug :string))
    :row    :unit
    :sql    "INSERT INTO cms_revisions (node_id, rev_num, title, body_md, author, note, created_at) SELECT id, 1, :title, :body_md, :author, :note, CURRENT_TIMESTAMP FROM cms_nodes WHERE parent_id = :parent_id AND slug = :slug")

  (def-turso-query update-node
    :params ((:title :string) (:summary :string) (:body-md :string)
             (:acl-preset :string) (:published :i64) (:current-rev :i64)
             (:author :string) (:id :i64))
    :row    :unit
    :sql    "UPDATE cms_nodes SET title = :title, summary = :summary, body_md = :body_md, acl_preset = :acl_preset, published = :published, current_rev = :current_rev, author = :author, updated_at = CURRENT_TIMESTAMP WHERE id = :id")

  (def-turso-query restore-node
    :params ((:title :string) (:body-md :string) (:current-rev :i64)
             (:author :string) (:id :i64))
    :row    :unit
    :sql    "UPDATE cms_nodes SET title = :title, body_md = :body_md, current_rev = :current_rev, author = :author, updated_at = CURRENT_TIMESTAMP WHERE id = :id")

  (def-turso-query delete-revs
    :params ((:node-id :i64))
    :row    :unit
    :sql    "DELETE FROM cms_revisions WHERE node_id = :node_id")

  (def-turso-query delete-node
    :params ((:id :i64))
    :row    :unit
    :sql    "DELETE FROM cms_nodes WHERE id = :id"))

;;; Pure String, Validation, Tree, & VHM Path Helpers -------------------------

(def-fn split-path-segments ((path :string) -> (:list :string))
  (filter non-empty? (str:split #\/ path)))

(def-fn join-with ((sep :string) (parts (:list :string)) -> :string)
  (match parts
    ((Nil) "")
    ((Cons head (Nil)) head)
    ((Cons head rest) (cat head sep (join-with sep rest)))))

(def-fn %strip-trailing-slashes ((s :string) -> :string)
  (if (<= (str:length s) 1)
      s
      (match (str:strip-suffix "/" s)
        ((Some shorter) (%strip-trailing-slashes shorter))
        ((None)         s))))

(def-fn normalize-vhm-root ((raw :string) -> :string)
  (let ((t (str-trim raw)))
    (if (str-empty? t)
        ""
        (let ((trimmed (%strip-trailing-slashes t)))
          (match (str:strip-prefix "/" trimmed)
            ((Some _) trimmed)
            ((None)   (cat "/" trimmed)))))))

(def-fn valid-slug? ((slug :string) -> :bool)
  (and (<= (str:length slug) cms-max-slug-bytes)
       (eff:valid-slug? slug)))

(def-fn valid-kind? ((kind :string) -> :bool)
  (or (== kind "folder") (== kind "page")))

(def-fn valid-acl-preset? ((preset :string) -> :bool)
  (or (== preset "public") (== preset "members") (== preset "admin_only")))

(def-fn find-node-by-id ((node-id :i64) (nodes (:list CmsNode)) -> (:opt CmsNode))
  (find-by (fn (n) (== (.id n) node-id)) nodes))

(def-fn find-child-by-slug ((parent-id :i64) (slug :string) (nodes (:list CmsNode)) -> (:opt CmsNode))
  (find-by (fn (n) (and (== (node-parent-id n) parent-id) (== (.slug n) slug))) nodes))

(def-fn list-children-of ((parent-id :i64) (nodes (:list CmsNode)) -> (:list CmsNode))
  (filter (fn (n) (== (node-parent-id n) parent-id)) nodes))

(def-fn %build-lineage-acc ((cur :i64) (remaining :ufix) (nodes (:list CmsNode)) (acc (:list CmsNode)) -> (:list CmsNode))
  (if (or (== cur 0) (== remaining 0))
      acc
      (match (find-node-by-id cur nodes)
        ((None) acc)
        ((Some n)
         (%build-lineage-acc (node-parent-id n) (- remaining 1) nodes (Cons n acc))))))

(def-fn build-node-lineage ((node-id :i64) (all-nodes (:list CmsNode)) -> (:list CmsNode))
  (%build-lineage-acc node-id (+ (count all-nodes) 1) all-nodes Nil))

(def-fn can-principals-view-node? ((principals (:list mer:Principal)) (node-id :i64) (all-nodes (:list CmsNode)) -> :bool)
  (let ((ctx (build-cms-context-lineage (build-node-lineage node-id all-nodes) "")))
    (mer:acl-allowed? (mer:acl-permits-lineage? ctx principals "view"))))

(def-fn lineage-slugs ((lineage (:list CmsNode)) -> (:list :string))
  (map .slug lineage))

(def-fn node-rel-path-from-lineage ((lineage (:list CmsNode)) -> :string)
  (join-with "/" (lineage-slugs lineage)))

(def-fn node-rel-path ((node-id :i64) (all-nodes (:list CmsNode)) -> :string)
  (node-rel-path-from-lineage (build-node-lineage node-id all-nodes)))

(def-fn %strip-segment-prefix ((prefix (:list :string)) (segs (:list :string)) -> (:opt (:list :string)))
  (match (Tuple prefix segs)
    ((Tuple (Nil) rest) (Some rest))
    ((Tuple (Cons p pr) (Cons s sr))
     (if (== p s) (%strip-segment-prefix pr sr) None))
    (_ None)))

(def-fn cms-wiki-path ((slugs (:list :string)) (vhm-root :string) (view-elem :string) -> :string)
  "Build a canonical wiki traversal or `@@view` path honoring `X-VHM-Root` virtual-root stripping."
  (let* ((base-segs (Cons "wiki" slugs))
         (norm-vhm  (normalize-vhm-root vhm-root))
         (vhm-segs  (if (str-empty? norm-vhm) Nil (split-path-segments norm-vhm)))
         (stripped  (match vhm-segs
                      ((Nil) base-segs)
                      (_     (opt-or base-segs (%strip-segment-prefix vhm-segs base-segs)))))
         (elems     (if (non-empty? view-elem) (singleton view-elem) Nil))
         (combined  (append stripped elems)))
    (match combined
      ((Nil) "/")
      ((Cons "wiki" (Nil))
       (cat "/" "wiki" (if (str-empty? view-elem) "/" "")))
      (_ (cat "/" (join-with "/" combined))))))

(def-fn cms-wiki-index-path ((vhm-root :string) -> :string)
  (cms-wiki-path Nil vhm-root ""))

(def-fn cms-wiki-root-view-path ((view-elem :string) (vhm-root :string) -> :string)
  (cms-wiki-path Nil vhm-root view-elem))

(def-fn cms-node-path ((node-id :i64) (all-nodes (:list CmsNode)) (vhm-root :string) -> :string)
  (cms-wiki-path (lineage-slugs (build-node-lineage node-id all-nodes)) vhm-root ""))

(def-fn cms-lineage-view-path ((lineage (:list CmsNode)) (view-elem :string) (vhm-root :string) -> :string)
  (cms-wiki-path (lineage-slugs lineage) vhm-root view-elem))

(def-fn cms-node-view-path ((node-id :i64) (all-nodes (:list CmsNode)) (view-elem :string) (vhm-root :string) -> :string)
  (cms-wiki-path (lineage-slugs (build-node-lineage node-id all-nodes)) vhm-root view-elem))

(def-fn cms-child-path ((parent-id :i64) (slug :string) (all-nodes (:list CmsNode)) (vhm-root :string) -> :string)
  (let ((parent-slugs (if (== parent-id 0) Nil (lineage-slugs (build-node-lineage parent-id all-nodes)))))
    (cms-wiki-path (append parent-slugs (singleton slug)) vhm-root "")))

(def-fn %collect-subtree-rec ((node-id :i64) (all-nodes (:list CmsNode)) (depth :ufix) -> (:list :i64))
  (if (== depth 0)
      (singleton node-id)
      (let* ((kids (list-children-of node-id all-nodes))
             (kid-ids (fold (fn (acc ch)
                              (append acc (%collect-subtree-rec (.id ch) all-nodes (- depth 1))))
                            Nil
                            kids)))
        (append kid-ids (singleton node-id)))))

(def-fn collect-subtree-postorder ((node-id :i64) (all-nodes (:list CmsNode)) -> (:list :i64))
  "Collect subtree node IDs in postorder (children before parent) for FK-safe deletion."
  (%collect-subtree-rec node-id all-nodes (+ (count all-nodes) 1)))

(def-fn %default-expanded-folders ((nodes (:list CmsNode)) -> (:list :string))
  (map (fn (n) (node-rel-path (.id n) nodes))
       (filter (fn (n) (== (.kind n) "folder")) nodes)))

(def-fn default-expanded-csv ((visible-nodes (:list CmsNode)) -> :string)
  (join-with "," (%default-expanded-folders visible-nodes)))

;;; Idempotent Starter Seed (`seed-cms-data!`) --------------------------------

(def-fn %id-err->mer ((err id:IdentityError) -> MerError)
  (mer:status-code->mer-error (id:identity-error->status err) (id:identity-error-message err)))

(def-fn %seed-one-node ((tx sql:SqlTx) (id :i64) (parent-id (:opt :i64)) (slug :string) (kind :string)
                        (title :string) (summary :string) (body-md :string) (acl-preset :string) (author :string)
                        -> (Effect MerEnv sql:SqlError Unit))
  (do
    (sql:tx-exec tx insert-seed-node
                 :id id :parent-id parent-id :slug slug :kind kind
                 :title title :summary summary :body-md body-md
                 :acl-preset acl-preset :author author)
    (sql:tx-exec tx insert-rev
                 :node-id id :rev-num 1 :title title :body-md body-md
                 :author author :note "Initial starter seed")
    (eff:eff-unit)))

(def-fn %seed-starter-nodes-in-tx ((tx sql:SqlTx) -> (Effect MerEnv sql:SqlError Unit))
  (do
    (existing <- (sql:tx-query-one tx count-nodes))
    (if (> existing 0)
        (eff:eff-unit)
        (do
          (%seed-one-node tx 1 None "docs" "folder"
            "Documentation"
            "Core manuals and regional architecture references."
            (cat "# Documentation" cms-nl2
                 "Browse technical guides persisted in **Turso MVCC** inside a bounded `Region[MerSqlSeg]` partition.")
            "public" "admin")
          (%seed-one-node tx 2 None "guides" "folder"
            "Guides"
            "Hands-on walkthroughs for Pyramid hybrid traversal and ACL security."
            (cat "# Guides" cms-nl2
                 "Practical recipes covering URL traversal, MultiView negotiation, and Data Protection identity sessions.")
            "public" "editor")
          (%seed-one-node tx 3 None "admin" "folder"
            "Administration"
            "Restricted operations folder protected by DENY_ALL + role:admin."
            (cat "# Administration" cms-nl2
                 "Restricted to `role:admin`. Guests, viewers, and editors receive `403 Forbidden`.")
            "admin_only" "admin")
          (%seed-one-node tx 4 (Some 1) "getting-started" "page"
            "Getting Started"
            "Launch the SQL-backed Mer Traversal CMS and explore its workflows."
            (cat "# Getting Started" cms-nl2
                 "Welcome to **Mer Traversal CMS**, a hierarchical Turso MVCC wiki built on `@mpkgs/mer`." cms-nl2
                 "## Key Capabilities" cms-nl2
                 "- Nested folders and pages traversed dynamically from `cms_nodes`" cms-nl
                 "- MultiView negotiation for `text/html`, `text/markdown`, and `application/json`" cms-nl
                 "- Immutable revision history with one-click restore in `cms_revisions` under `mer_tm` `BEGIN CONCURRENT` + `mer_retry`" cms-nl
                 "- Data Protection keyring identity cookies with `ProtectedRequestGrant` CSRF protection" cms-nl2
                 "```bash" cms-nl
                 "./dist/bin/mer_traversal_cms serve --db-url wiki.db" cms-nl
                 "```")
            "public" "editor")
          (%seed-one-node tx 5 (Some 1) "architecture" "page"
            "Architecture & Memory Model"
            "How 8 disjoint regional segments power zero-leak HTTP + Turso MVCC + Identity + Web Security."
            (cat "# Architecture & Memory Model" cms-nl2
                 "Every request runs inside a fixed consumer budget split across **8 disjoint segments**:" cms-nl2
                 "- 5 core ASGI/Effect segments" cms-nl
                 "- `MerSqlSeg` for bounded Turso MVCC queries and `BEGIN CONCURRENT` transactions" cms-nl
                 "- `MerIdentitySeg` for hardened `identity_rs` authentication, RBAC role claims, and antiforgery" cms-nl
                 "- `MerWebSeg` for per-request CSP nonces and browser security headers" cms-nl2
                 "> Zero global-heap escapes and `active_bytes=0` verified on clean shutdown.")
            "public" "admin")
          (%seed-one-node tx 6 (Some 2) "traversal-acl" "page"
            "Hybrid Traversal & ACLs"
            "How SqlCmsRootFactory resolves /wiki/*traverse paths and ACE lineage."
            (cat "# Hybrid Traversal & ACLs" cms-nl2
                 "Routes like `/wiki/*traverse` resolve path segments against `cms_nodes` and detect `@@view` selectors:" cms-nl2
                 "- `@@edit` requires `permission=\"edit\"` (`editor` or `admin`)" cms-nl
                 "- `@@new` creates child folders or pages under the traversed node" cms-nl
                 "- `@@history` lists revisions and `@@restore` appends a restored head revision" cms-nl
                 "- `@@delete` requires `permission=\"delete\"` (`admin` via `ALL_PERMISSIONS`)")
            "public" "editor")
          (%seed-one-node tx 7 (Some 3) "settings" "page"
            "System Settings"
            "Admin-only configuration notes protected by child-to-root DENY_ALL."
            (cat "# System Settings" cms-nl2
                 "This page inherits `admin_only` (`Allow(role:admin, ALL_PERMISSIONS)` + `DENY_ALL`)." cms-nl2
                 "- Session cookie: `.MerCms.Auth` (Data Protection AES-256-CBC + HMAC-SHA256, `HttpOnly`, `SameSite=Lax`)" cms-nl
                 "- CSRF policy: `identity_rs` `ProtectedRequestGrant` antiforgery verified against trusted origins" cms-nl
                 "- Static assets: Vite manifest bundle served at `/static/`")
            "admin_only" "admin")))))

(def-fn %ensure-identity-initialized! ((pool sql:SqlPool) -> (Effect MerEnv MerError Unit))
  "Initialize `identity_rs` on `pool` only if not already initialized by the caller/test harness."
  (eff:eff-catch-all
   (eff:eff-void (eff:eff-map-error %id-err->mer (id:identity-list-roles)))
   (fn (_)
     (do
       (env-key <- (eff:eff-catch-all
                    (eff:eff-map (fn (opt) (opt-or "" opt))
                                 (eff:config-get "MER_IDENTITY_SIGNING_KEY"))
                    (fn (_) (eff:eff-succeed ""))))
       (let key = (if (non-empty? env-key) env-key cms-default-signing-key))
       (eff:eff-map-error %id-err->mer (id:identity-init-with-key-string pool key))))))

(def-fn %find-user-id-by-name ((uname :string) (users (:list id:IdentityAccountRecord)) -> (:opt id:IdentityUserId))
  (let ((target (str:downcase uname)))
    (map (fn (rec) (id:IdentityUserId (id:account-record-id rec)))
         (find-by (fn (rec) (== (str:downcase (id:account-record-username rec)) target)) users))))

(def-fn %ensure-demo-user! ((uname :string) (password :string) -> (Effect MerEnv MerError id:IdentityUserId))
  (do
    (users <- (eff:eff-map-error %id-err->mer (id:identity-list-users)))
    (match (%find-user-id-by-name uname users)
      ((Some uid) (eff:eff-succeed uid))
      ((None)     (eff:eff-map-error %id-err->mer (id:identity-signup uname password))))))

(def-fn %grant-claim-idempotent! ((uid id:IdentityUserId) (role :string) (perm :string) -> (Effect MerEnv MerError Unit))
  (eff:eff-catch-all
   (eff:eff-map-error %id-err->mer (id:identity-grant-role-claim uid role perm))
   (fn (err)
     (if (== (mer:mer-error-status err) 409)
         (eff:eff-unit)
         (eff:eff-fail err)))))

(def-fn seed-cms-data! ((pool sql:SqlPool) -> (Effect MerEnv MerError Unit))
  "Idempotently seed starter Turso MVCC wiki nodes, initial revisions, and `identity_rs` roles/users."
  (do
    (sql:with-tx-mapped pool TxConcurrent sql-error->mer-error
      (fn (tx) (eff:eff-map-error sql-error->mer-error (%seed-starter-nodes-in-tx tx))))
    (%ensure-identity-initialized! pool)
    (viewer-uid <- (%ensure-demo-user! cms-demo-viewer-user cms-demo-viewer-pass))
    (editor-uid <- (%ensure-demo-user! cms-demo-editor-user cms-demo-editor-pass))
    (admin-uid  <- (%ensure-demo-user! cms-demo-admin-user  cms-demo-admin-pass))
    (%grant-claim-idempotent! viewer-uid "viewer" "view")
    (%grant-claim-idempotent! editor-uid "editor" "view")
    (%grant-claim-idempotent! editor-uid "editor" "edit")
    (%grant-claim-idempotent! editor-uid "editor" "cms:dashboard:view")
    (%grant-claim-idempotent! editor-uid "editor" "cms:pages:view")
    (%grant-claim-idempotent! editor-uid "editor" "cms:pages:create")
    (%grant-claim-idempotent! editor-uid "editor" "cms:pages:edit")
    (%grant-claim-idempotent! admin-uid  "admin"  "view")
    (%grant-claim-idempotent! admin-uid  "admin"  "edit")
    (%grant-claim-idempotent! admin-uid  "admin"  "delete")
    (%grant-claim-idempotent! admin-uid  "editor" "edit")
    (%grant-claim-idempotent! admin-uid  "admin"  "cms:dashboard:view")
    (%grant-claim-idempotent! admin-uid  "admin"  "cms:pages:view")
    (%grant-claim-idempotent! admin-uid  "admin"  "cms:pages:create")
    (%grant-claim-idempotent! admin-uid  "admin"  "cms:pages:edit")
    (%grant-claim-idempotent! admin-uid  "admin"  "cms:pages:delete")
    (eff:eff-unit)))
