;;;; examples_cl/mer_traversal_cms/handlers.lisp
;;;;
;;;; First-Imposition Pyramid handlers, custom `:markdown` `NamedRenderer`,
;;;; `cms-headers-tween`, `cms-before-render`, SQL-backed `cms-traverse`,
;;;; MultiView dispatch, CSRF-protected Turso MVCC mutations, HTTP-streamed
;;;; HTML5 DSD Suspense (`/stream`), and styled `404`/`403` exception views —
;;;; ZERO `(lisp ...)`, ZERO hardcoded HTML/JSON strings, ZERO magic numbers.

(cl:in-package #:mer-traversal-cms)

;;; Malli Input & Renderer Schemas (ONE Univocal Decode per Form/Renderer) ----

(def-schema CmsMarkdownMeta
  (:map
    (:site-name  (:string :default cms-site-name))
    (:cms-title  (:string :default ""))
    (:cms-slug   (:string :default "page"))
    (:cms-path   (:string :default (cms-wiki-index-path "")))
    (:cms-rev    (:string :default "1"))
    (:cms-author (:string :default "system"))
    (:cms-acl    (:string :default "public"))
    (:body-md    (:string :default ""))))

(def-schema LoginFormInput
  (:map
    (:username (:string :trim t :default ""))
    (:password (:string :default ""))))

(def-schema WikiEditInput
  (:map
    (:title      (:string :trim t :default ""))
    (:summary    (:string :trim t :default ""))
    (:body-md    (:string :default ""))
    (:acl-preset (:string :trim t :default ""))
    (:published  (:string :trim t :default ""))
    (:note       (:string :trim t :default ""))))

(def-schema WikiNewInput
  (:map
    (:slug       (:string :trim t :default ""))
    (:title      (:string :trim t :default ""))
    (:kind       (:string :trim t :default "page"))
    (:acl-preset (:string :trim t :default "public"))
    (:body-md    (:string :default ""))
    (:summary    (:string :trim t :default ""))))

(def-schema WikiRestoreInput
  (:map
    (:rev-num (:string :trim t :default ""))))

;;; Custom `:markdown` Renderer, Tween, & `BeforeRender` Subscriber -----------

(mer:def-before-render cms-before-render (req)
  (:site-name cms-site-name))

(mer:def-renderer markdown-renderer (input)
  :name :markdown
  (let* ((raw-params (match (eff:json-parse-value 128 (mer:renderer-input-value input))
                       ((Ok jv)
                        (match (eff:params-from-json jv)
                          ((Ok p)  (eff:params-merge (mer:renderer-globals-params input) p))
                          ((Err _) (eff:params-set "body_md" (mer:renderer-input-value input)
                                                   (mer:renderer-globals-params input)))))
                       ((Err _) (eff:params-set "body_md" (mer:renderer-input-value input)
                                                (mer:renderer-globals-params input)))))
         (meta       (match (eff:params-decode CmsMarkdownMeta-schema raw-params)
                       ((Ok m)  m)
                       ((Err _) (CmsMarkdownMeta cms-site-name "" "page" (cms-wiki-index-path "")
                                                 "1" "system" "public" (mer:renderer-input-value input)))))
         (md         (cat "# " (.cms-title meta) cms-nl2
                          "- Site: " (.site-name meta) cms-nl
                          "- Path: `" (.cms-path meta) "`" cms-nl
                          "- Revision: " (.cms-rev meta) cms-nl
                          "- Author: " (.cms-author meta) cms-nl
                          "- ACL: " (.cms-acl meta) cms-nl2
                          (.body-md meta) cms-nl))
         (disp       (cat "inline; filename=\"" (.cms-slug meta) ".md\"")))
    (Ok (with-headers
         (mer:resp :status 200 :content-type "text/markdown; charset=utf-8" :body (eff:octets-from-string md))
         :x-mer-renderer "markdown"
         :content-disposition disp))))

(def-fn %header-present? ((lower-name :string) (hdrs (:list srv:HeaderPair)) -> :bool)
  (opt-some? (find-by (fn (h) (== (str:downcase (srv:header-pair-name h)) lower-name)) hdrs)))

(eff:def-const %ctype-renderer-tags (:list (:tuple :string :string))
  (make-list (Tuple "text/html"        "html")
             (Tuple "application/json" "json")
             (Tuple "text/markdown"    "markdown")))

(def-fn %renderer-tag-for-ctype ((ctype :string) -> (:opt :string))
  (let ((lc (str:downcase ctype)))
    (map snd (find-by (fn (p) (str-starts-with? lc (fst p))) %ctype-renderer-tags))))

(mer:def-tween cms-headers-tween (next req)
  :over  :mer-db/retry-tween
  :under :ingress
  (resp <- (next req))
  (if (== (mer:response-flags resp) srv:+response-flag-stream+)
      (eff:eff-succeed resp)
      (let* ((r1 (with-header resp :x-mer-cms-tween "active"))
             (r2 (if (%header-present? "x-mer-renderer" (mer:response-headers r1))
                     r1
                     (match (%renderer-tag-for-ctype (mer:response-content-type r1))
                       ((Some tag) (with-header r1 :x-mer-renderer tag))
                       ((None)     r1)))))
        (eff:eff-succeed r2))))

;;; Auth, Principal, Role, Flash, & Visibility Helpers ------------------------

(def-record %ViewerInfo (:accessors False)
  (:username     :string)
  (:roles-label  :string)
  (:primary-role :string)
  (:principals   (:list mer:Principal)))

(def-fn %has-role-ci? ((target :string) (roles (:list :string)) -> :bool)
  (opt-some? (find-by (fn (r) (== (str:downcase r) target)) roles)))

(def-fn %viewer-info ((req (MerRequest CmsContext)) -> (Effect MerEnv MerError %ViewerInfo))
  (do
    (ctx-opt <- (eff:eff-catch-all (identity-ctx req) (fn (_) (eff:eff-succeed None))))
    (prins   <- (eff:eff-catch-all (effective-principals req) (fn (_) (eff:eff-succeed (singleton Everyone)))))
    (match ctx-opt
      ((None)
       (eff:eff-succeed (%ViewerInfo "" "guest" "guest" prins)))
      ((Some ctx)
       (let* ((roles   (id:auth-ctx-roles ctx))
              (is-adm  (%has-role-ci? "admin" roles))
              (is-ed   (%has-role-ci? "editor" roles))
              (primary (cond (is-adm "admin") (is-ed "editor") (True "viewer")))
              (label   (if is-adm "admin, editor" primary)))
         (eff:eff-succeed
          (%ViewerInfo (id:auth-ctx-username ctx) label primary prins)))))))

(def-fn %filter-visible-nodes ((principals (:list mer:Principal)) (all (:list CmsNode)) -> (:list CmsNode))
  (filter (fn (n) (can-principals-view-node? principals (.id n) all)) all))

(def-fn %enrich-recent-revs ((principals (:list mer:Principal)) (rows (:list CmsRecentRevRow))
                             (all (:list CmsNode)) (vhm-root :string) -> (:list CmsRecentRev))
  (map (fn (r)
         (CmsRecentRev (.node-id r) (.slug r) (.node-title r)
                       (cms-node-path (.node-id r) all vhm-root)
                       (.rev-num r) (.author r) (.note r) (.created-at r)))
       (filter (fn (r) (can-principals-view-node? principals (.node-id r) all)) rows)))

(def-fn %read-flash ((req (MerRequest CmsContext)) -> (Effect MerEnv MerError :string))
  (let ((q-flash (opt-or "" (query-param req "flash"))))
    (if (non-empty? q-flash)
        (eff:eff-succeed q-flash)
        (eff:eff-catch-all
         (eff:eff-map (fn (opt) (opt-or "" opt)) (pop-flash req))
         (fn (_) (eff:eff-succeed ""))))))

(def-fn %req-vhm-root ((req (MerRequest CmsContext)) -> :string)
  (let ((ctx-vhm (.vhm-root (req-context req))))
    (if (non-empty? ctx-vhm) ctx-vhm (request-vhm-root req))))

(def-fn %current-node-or-404 ((req (MerRequest CmsContext)) (all (:list CmsNode)) -> (Effect MerEnv MerError CmsNode))
  (match (.node (req-context req))
    ((None)
     (eff:eff-fail (mer:HttpNotFound "Wiki page not found")))
    ((Some ctx-node)
     (match (find-node-by-id (.id ctx-node) all)
       ((Some live) (eff:eff-succeed live))
       ((None)      (eff:eff-fail (mer:HttpNotFound "Wiki page not found")))))))

(def-fn %redirect-wiki-trailing-slash ((req (MerRequest CmsContext)) -> (Effect MerEnv MerError MerResponse))
  (let* ((base (cms-wiki-index-path ""))
         (q    (mer:request-query req))
         (loc  (if (non-empty? q) (cat base "?" q) base)))
    (redirect-response 301 loc)))

;;; Live SQL-Backed Pyramid Traverser (`cms-traverse`) ------------------------

(def-record %WalkState (:accessors False)
  (:parent-id :i64)
  (:lineage   (:list CmsNode))
  (:traversed (:list :string))
  (:view-name :string)
  (:subpath   (:list :string)))

(def-fn %walk-cms-segments ((segs (:list :string)) (all (:list CmsNode)) (st %WalkState)
                            -> (Result MerError %WalkState))
  (match segs
    ((Nil)
     (Ok (%WalkState (.parent-id st) (reverse (.lineage st)) (reverse (.traversed st))
                     (.view-name st) (.subpath st))))
    ((Cons seg rest)
     (match (str:strip-prefix "@@" seg)
       ((Some vname)
        (Ok (%WalkState (.parent-id st) (reverse (.lineage st)) (reverse (.traversed st))
                        vname rest)))
       ((None)
        (match (find-child-by-slug (.parent-id st) seg all)
          ((None)
           (Err (mer:HttpNotFound (cat "Wiki page not found: " seg))))
          ((Some child)
           (%walk-cms-segments rest all
             (%WalkState (.id child)
                         (Cons child (.lineage st))
                         (Cons (.slug child) (.traversed st))
                         "" Nil)))))))))

(def-fn cms-traverse ((req (MerRequest CmsContext)) -> (Effect MerEnv MerError (MerRequest CmsContext)))
  "Traverse `/wiki/*traverse` live against Turso `cms_nodes`, wiring `CmsContext`,
   child-to-root `__acl__` lineage, `@@view` selector, and `X-VHM-Root`."
  (let ((vhm (normalize-vhm-root (opt-or "" (req-header req "x-vhm-root")))))
    (if (not (== (mer:request-route-name req) "wiki-traverse"))
        (eff:eff-succeed (mer:request-with-context req (cms-root-context-with-vhm vhm)))
        (do
          (nodes <- (db-query req all-nodes))
          (let raw-trav = (opt-or "" (match-param req "traverse")))
          (let segs = (split-path-segments raw-trav))
          (walked <- (eff:eff-from-result (%walk-cms-segments segs nodes (%WalkState 0 Nil Nil "" Nil))))
          (let ctx = (build-cms-context-lineage (.lineage walked) vhm))
          (let ctx-name = (if (== (.parent-id walked) 0) "CmsRoot" "CmsNode"))
          (eff:eff-succeed
           (mer:request-with-context-name
            (mer:request-with-traversal
             req ctx (.traversed walked) (.subpath walked) (.view-name walked))
            ctx-name))))))

;;; Styled `404` & `403` Exception Views --------------------------------------

(def-fn %render-error-page-response
    ((req (MerRequest CmsContext)) (err MerError) (code :u16) (heading :string) (tag :string)
     -> (Effect MerEnv MerError MerResponse))
  (do
    (viewer <- (%viewer-info req))
    (let vhm = (%req-vhm-root req))
    (let raw-detail = (mer:mer-error-message err))
    (let detail = (if (non-empty? raw-detail) raw-detail heading))
    (resp <- (html-status req code
               (cms-error-page req code heading detail (req-path req)
                               :username (.username viewer)
                               :roles-label (.roles-label viewer)
                               :primary-role (.primary-role viewer)
                               :virtual-root vhm)))
    (eff:eff-succeed
     (with-headers resp :x-mer-renderer "html" :x-mer-exception-view tag))))

(def-exception-handler cms-not-found-view ((req (MerRequest CmsContext)) err)
  (if (== (req-path req) "/wiki")
      (%redirect-wiki-trailing-slash req)
      (%render-error-page-response req err 404 "Page Not Found" "notfound")))

(def-exception-handler cms-forbidden-view ((req (MerRequest CmsContext)) err)
  (%render-error-page-response req err 403 "Access Forbidden" "forbidden"))

;;; Public Workspace, Auth, & Search MultiView Handlers -----------------------

(def-handler home-view ((req (MerRequest CmsContext)))
  (viewer <- (%viewer-info req))
  (flash  <- (%read-flash req))
  (csrf   <- (maybe-csrf req "POST" (req-path req)))
  (nodes  <- (db-query req all-nodes))
  (revs   <- (db-query req recent-revs :limit cms-dashboard-recent-limit))
  (let vhm     = (%req-vhm-root req))
  (let visible = (%filter-visible-nodes (.principals viewer) nodes))
  (let top     = (list-children-of 0 visible))
  (let recent  = (%enrich-recent-revs (.principals viewer) revs nodes vhm))
  (eff:eff-succeed
   (cms-home-page req top visible recent
                  :username (.username viewer)
                  :roles-label (.roles-label viewer)
                  :primary-role (.primary-role viewer)
                  :csrf-token csrf
                  :flash-msg flash
                  :virtual-root vhm)))

(def-handler login-get-view ((req (MerRequest CmsContext)))
  (viewer <- (%viewer-info req))
  (flash  <- (%read-flash req))
  (csrf   <- (maybe-csrf req "POST" (req-path req)))
  (nodes  <- (db-query req all-nodes))
  (let vhm     = (%req-vhm-root req))
  (let visible = (%filter-visible-nodes (.principals viewer) nodes))
  (eff:eff-succeed
   (cms-login-page req visible
                   :username (.username viewer)
                   :roles-label (.roles-label viewer)
                   :primary-role (.primary-role viewer)
                   :csrf-token csrf
                   :flash-msg flash
                   :virtual-root vhm)))

(def-fn %render-invalid-login ((req (MerRequest CmsContext)) -> (Effect MerEnv MerError MerResponse))
  (do
    (let vhm = (%req-vhm-root req))
    (resp <- (html-status req 401
               (cms-login-page req Nil
                               :error-message "Invalid username or password."
                               :virtual-root vhm)))
    (eff:eff-succeed (with-header resp :x-mer-renderer "html"))))

(def-handler login-post-view ((req (MerRequest CmsContext)))
  (inp <- (decode-body LoginFormInput-schema req))
  (let user = (.username inp))
  (let pw   = (.password inp))
  (if (or (str-empty? user) (str-empty? pw))
      (%render-invalid-login req)
      (eff:eff-catch-all
       (do
         (_ <- (remember! req user pw))
         (flash-redirect! req (cms-wiki-index-path (%req-vhm-root req)) (cat "Signed in as " user)))
       (fn (err)
         (let ((st (mer:mer-error-status err)))
           (if (or (== st 400) (== st 401) (== st 403))
               (%render-invalid-login req)
               (eff:eff-fail err)))))))

(def-handler logout-post-view ((req (MerRequest CmsContext)))
  (_ <- (forget! req))
  (login-url <- (url-path req :login))
  (redirect-response 303 login-url))

(def-fn %run-search-hits ((req (MerRequest CmsContext)) (principals (:list mer:Principal))
                          (nodes (:list CmsNode)) (query :string) (vhm :string)
                          -> (Effect MerEnv MerError (:list CmsSearchHit)))
  (do
    (matched <- (if (non-empty? query)
                    (db-query req search-nodes :pat (cat "%" query "%"))
                    (eff:eff-succeed nodes)))
    (eff:eff-succeed
     (map (fn (n) (CmsSearchHit n (cms-node-path (.id n) nodes vhm)))
          (filter (fn (n) (can-principals-view-node? principals (.id n) nodes)) matched)))))

(def-handler search-html-view ((req (MerRequest CmsContext)))
  (viewer <- (%viewer-info req))
  (flash  <- (%read-flash req))
  (csrf   <- (maybe-csrf req "POST" (req-path req)))
  (nodes  <- (db-query req all-nodes))
  (let query   = (str-trim (opt-or "" (query-param req "q"))))
  (let vhm     = (%req-vhm-root req))
  (let visible = (%filter-visible-nodes (.principals viewer) nodes))
  (hits <- (%run-search-hits req (.principals viewer) nodes query vhm))
  (eff:eff-succeed
   (cms-search-page req query hits visible
                    :username (.username viewer)
                    :roles-label (.roles-label viewer)
                    :primary-role (.primary-role viewer)
                    :csrf-token csrf
                    :flash-msg flash
                    :virtual-root vhm)))

(def-handler search-json-view ((req (MerRequest CmsContext)))
  (viewer <- (%viewer-info req))
  (nodes  <- (db-query req all-nodes))
  (let query = (str-trim (opt-or "" (query-param req "q"))))
  (let vhm   = (%req-vhm-root req))
  (hits <- (%run-search-hits req (.principals viewer) nodes query vhm))
  (eff:eff-succeed (CmsSearchJson query (count-i64 hits) (map search-hit->json hits))))

;;; Wiki Read MultiViews (`index`, `HTML`, `Markdown`, `JSON`, `@@edit`, `@@history`)

(def-handler wiki-index-view ((req (MerRequest CmsContext)))
  (if (== (req-path req) "/wiki")
      (%redirect-wiki-trailing-slash req)
      (do
        (viewer <- (%viewer-info req))
        (flash  <- (%read-flash req))
        (csrf   <- (maybe-csrf req "POST" (cms-wiki-root-view-path "@@new" (%req-vhm-root req))))
        (nodes  <- (db-query req all-nodes))
        (edit-d <- (req-has-permission req "edit"))
        (let vhm     = (%req-vhm-root req))
        (let visible = (%filter-visible-nodes (.principals viewer) nodes))
        (let top     = (list-children-of 0 visible))
        (resp <- (html-ok req
                   (cms-wiki-index-page req top visible (acl-allowed? edit-d)
                                        :username (.username viewer)
                                        :roles-label (.roles-label viewer)
                                        :primary-role (.primary-role viewer)
                                        :csrf-token csrf
                                        :flash-msg flash
                                        :virtual-root vhm)))
        (eff:eff-succeed (with-header resp :x-mer-renderer "html")))))

(def-handler wiki-html-view ((req (MerRequest CmsContext)))
  (viewer <- (%viewer-info req))
  (flash  <- (%read-flash req))
  (nodes  <- (db-query req all-nodes))
  (node   <- (%current-node-or-404 req nodes))
  (edit-d <- (req-has-permission req "edit"))
  (del-d  <- (req-has-permission req "delete"))
  (let vhm     = (%req-vhm-root req))
  (let path    = (cms-node-path (.id node) nodes vhm))
  (let lineage = (build-node-lineage (.id node) nodes))
  (let rel     = (node-rel-path-from-lineage lineage))
  (let visible = (%filter-visible-nodes (.principals viewer) nodes))
  (let kids    = (list-children-of (.id node) visible))
  (csrf <- (maybe-csrf req "POST" (cms-lineage-view-path lineage "@@new" vhm)))
  (eff:eff-succeed
   (cms-wiki-node-page req node path lineage kids visible
                       (acl-allowed? edit-d) (acl-allowed? del-d)
                       :username (.username viewer)
                       :roles-label (.roles-label viewer)
                       :primary-role (.primary-role viewer)
                       :csrf-token csrf
                       :flash-msg flash
                       :active-rel rel
                       :virtual-root vhm)))

(def-handler wiki-markdown-view ((req (MerRequest CmsContext)))
  (nodes <- (db-query req all-nodes))
  (node  <- (%current-node-or-404 req nodes))
  (let path = (cms-node-path (.id node) nodes (%req-vhm-root req)))
  (let payload-params =
    (eff:params-from-pairs
     (make-list (Tuple "cms_title"  (.title node))
                (Tuple "cms_slug"   (.slug node))
                (Tuple "cms_path"   path)
                (Tuple "cms_rev"    (i64->string (.current-rev node)))
                (Tuple "cms_author" (.author node))
                (Tuple "cms_acl"    (.acl-preset node))
                (Tuple "body_md"    (.body-md node)))))
  (mer-lift (eff:json-encode payload-params)))

(def-handler wiki-json-view ((req (MerRequest CmsContext)))
  (nodes <- (db-query req all-nodes))
  (node  <- (%current-node-or-404 req nodes))
  (let vhm  = (%req-vhm-root req))
  (let path = (cms-node-path (.id node) nodes vhm))
  (eff:eff-succeed (make-page-json node path vhm cms-site-name)))

(def-handler wiki-edit-get-view ((req (MerRequest CmsContext)))
  (viewer <- (%viewer-info req))
  (flash  <- (%read-flash req))
  (nodes  <- (db-query req all-nodes))
  (node   <- (%current-node-or-404 req nodes))
  (let vhm         = (%req-vhm-root req))
  (let path        = (cms-node-path (.id node) nodes vhm))
  (let edit-action = (cms-node-view-path (.id node) nodes "@@edit" vhm))
  (let lineage     = (build-node-lineage (.id node) nodes))
  (let rel         = (node-rel-path-from-lineage lineage))
  (let visible     = (%filter-visible-nodes (.principals viewer) nodes))
  (csrf <- (maybe-csrf req "POST" edit-action))
  (eff:eff-sync (fn () (mer:add-response-callback req (fn (_r resp) (with-header resp :x-mer-view "edit")))))
  (eff:eff-succeed
   (cms-edit-page req node path edit-action visible
                  :username (.username viewer)
                  :roles-label (.roles-label viewer)
                  :primary-role (.primary-role viewer)
                  :csrf-token csrf
                  :flash-msg flash
                  :active-rel rel
                  :virtual-root vhm)))

(def-handler wiki-history-view ((req (MerRequest CmsContext)))
  (viewer <- (%viewer-info req))
  (flash  <- (%read-flash req))
  (nodes  <- (db-query req all-nodes))
  (node   <- (%current-node-or-404 req nodes))
  (revs   <- (db-query req revisions-for-node :node-id (.id node)))
  (edit-d <- (req-has-permission req "edit"))
  (let vhm            = (%req-vhm-root req))
  (let path           = (cms-node-path (.id node) nodes vhm))
  (let restore-action = (cms-node-view-path (.id node) nodes "@@restore" vhm))
  (let lineage        = (build-node-lineage (.id node) nodes))
  (let rel            = (node-rel-path-from-lineage lineage))
  (let visible        = (%filter-visible-nodes (.principals viewer) nodes))
  (csrf <- (maybe-csrf req "POST" restore-action))
  (eff:eff-succeed
   (cms-history-page req node path restore-action revs visible (acl-allowed? edit-d)
                     :username (.username viewer)
                     :roles-label (.roles-label viewer)
                     :primary-role (.primary-role viewer)
                     :csrf-token csrf
                     :flash-msg flash
                     :active-rel rel
                     :virtual-root vhm)))

;;; CSRF-Protected Turso MVCC Mutations (`@@edit`, `@@new`, `@@restore`, `@@delete`)

(def-fn %parse-published-i64 ((raw :string) (fallback :i64) -> :i64)
  (let ((t (str:downcase (str-trim raw))))
    (cond
      ((str-empty? t) fallback)
      ((or (== t "1") (== t "true") (== t "on")) 1)
      (True 0))))

(def-fn %active-author ((req (MerRequest CmsContext)) -> (Effect MerEnv MerError :string))
  (do
    (uname <- (authenticated-username req))
    (let s = (opt-or "" uname))
    (eff:eff-succeed (if (non-empty? s) s "editor"))))

(def-handler wiki-edit-post-view ((req (MerRequest CmsContext)))
  (nodes <- (db-query req all-nodes))
  (node  <- (%current-node-or-404 req nodes))
  (inp   <- (decode-body WikiEditInput-schema req))
  (let title   = (if (non-empty? (.title inp)) (.title inp) (.title node)))
  (let acl     = (if (non-empty? (.acl-preset inp)) (.acl-preset inp) (.acl-preset node)))
  (require (valid-acl-preset? acl) (mer:HttpBadRequest "Invalid acl_preset"))
  (let pub-i64 = (%parse-published-i64 (.published inp) (.published node)))
  (author <- (%active-author req))
  (let note     = (if (non-empty? (.note inp)) (.note inp) "Updated via editor"))
  (let next-rev = (+ (.current-rev node) 1))
  (let dest     = (cms-node-path (.id node) nodes (%req-vhm-root req)))
  (db-exec req update-node
           :title title :summary (.summary inp) :body-md (.body-md inp)
           :acl-preset acl :published pub-i64 :current-rev next-rev
           :author author :id (.id node))
  (db-exec req insert-rev
           :node-id (.id node) :rev-num next-rev :title title :body-md (.body-md inp)
           :author author :note note)
  (flash-redirect! req dest (cat "Saved rev #" (i64->string next-rev))))

(def-handler wiki-new-post-view ((req (MerRequest CmsContext)))
  (nodes <- (db-query req all-nodes))
  (inp   <- (decode-body WikiNewInput-schema req))
  (let slug  = (.slug inp))
  (let title = (.title inp))
  (let kind  = (if (non-empty? (.kind inp)) (.kind inp) "page"))
  (let acl   = (if (non-empty? (.acl-preset inp)) (.acl-preset inp) "public"))
  (require (valid-slug? slug)       (mer:HttpBadRequest "Invalid slug"))
  (require (non-empty? title)       (mer:HttpBadRequest "Title is required"))
  (require (valid-kind? kind)       (mer:HttpBadRequest "Invalid kind"))
  (require (valid-acl-preset? acl)  (mer:HttpBadRequest "Invalid acl_preset"))
  (let parent-opt = (map .id (.node (req-context req))))
  (let parent-id  = (opt-or 0 parent-opt))
  (require (opt-none? (find-child-by-slug parent-id slug nodes))
           (mer:HttpConflict "Duplicate sibling slug"))
  (author <- (%active-author req))
  (let body-md = (if (non-empty? (.body-md inp)) (.body-md inp) (cat "# " title cms-nl2 "New wiki content.")))
  (let summary = (if (non-empty? (.summary inp)) (.summary inp) title))
  (let dest    = (cms-child-path parent-id slug nodes (%req-vhm-root req)))
  (db-exec req insert-node
           :parent-id parent-opt :slug slug :kind kind
           :title title :summary summary :body-md body-md
           :acl-preset acl :published 1 :author author)
  (_ <- (if (== parent-id 0)
            (eff:eff-void
             (db-exec req insert-rev-root-slug
                      :title title :body-md body-md :author author
                      :note "Initial creation" :slug slug))
            (eff:eff-void
             (db-exec req insert-rev-child-slug
                      :title title :body-md body-md :author author
                      :note "Initial creation" :parent-id parent-id :slug slug))))
  (flash-redirect! req dest (cat "Created " title)))

(def-handler wiki-restore-post-view ((req (MerRequest CmsContext)))
  (nodes <- (db-query req all-nodes))
  (node  <- (%current-node-or-404 req nodes))
  (inp   <- (decode-body WikiRestoreInput-schema req))
  (let target-rev = (opt-or 0 (parse-i64 (.rev-num inp))))
  (require (> target-rev 0) (mer:HttpBadRequest "Valid rev_num required"))
  (rev-opt <- (db-query-opt req revision-by-num :node-id (.id node) :rev-num target-rev))
  (rev <- (eff:eff-from-optional (fn () (mer:HttpNotFound "Revision not found")) rev-opt))
  (author <- (%active-author req))
  (let next-rev = (+ (.current-rev node) 1))
  (let dest     = (cms-node-path (.id node) nodes (%req-vhm-root req)))
  (db-exec req restore-node
           :title (.title rev) :body-md (.body-md rev)
           :current-rev next-rev :author author :id (.id node))
  (db-exec req insert-rev
           :node-id (.id node) :rev-num next-rev
           :title (.title rev) :body-md (.body-md rev)
           :author author :note (cat "Restored from rev #" (i64->string target-rev)))
  (flash-redirect! req dest (cat "Restored rev #" (i64->string target-rev))))

(def-handler wiki-delete-post-view ((req (MerRequest CmsContext)))
  (nodes <- (db-query req all-nodes))
  (node  <- (%current-node-or-404 req nodes))
  (let parent-dest = (cms-node-path (node-parent-id node) nodes (%req-vhm-root req)))
  (let ids         = (collect-subtree-postorder (.id node) nodes))
  (_ <- (eff:eff-for-each ids
          (fn (nid)
            (do
              (db-exec req delete-revs :node-id nid)
              (db-exec req delete-node :id nid)
              (eff:eff-unit)))))
  (flash-redirect! req parent-dest (cat "Deleted " (.title node))))

;;; Live SQL HTTP-Streamed HTML5 DSD Suspense (`/stream`) ---------------------

(def-handler stream-view ((req (MerRequest CmsContext)))
  (viewer <- (%viewer-info req))
  (nodes  <- (db-query req all-nodes))
  (revs   <- (db-query req recent-revs :limit cms-stream-feed-limit))
  (let vhm    = (%req-vhm-root req))
  (let recent = (%enrich-recent-revs (.principals viewer) revs nodes vhm))
  (stream-suspense-response req (build-cms-stream-doc req vhm recent)))
