;;;; examples_cl/mer_traversal_cms/views.lisp
;;;;
;;;; Typed `effect_html` + `@ui-sdk/web` SSR views achieving 100% 1:1 DOM, CSS class,
;;;; ID, `data-*` attribute, and custom-element parity with `examples/mer_traversal_cms/cms/{ui,pages}.mojo`:
;;;;   - Document shell (`cms-doc`) with CSP nonce meta & Vite assets
;;;;   - Full Workspace shell (`cms-workspace`) with recursive `<ui-tree>` & toast/confirm dialogs
;;;;   - Reusable components (`cms-acl-select`, `cms-new-node-dialog`, `cms-child-cards`, `cms-recent-revs`)
;;;;   - All 8 pages (Home, Wiki Index, Wiki Node, Edit, History, Search, Login, Error 404/403)
;;;;   - Streaming HTML5 DSD Suspense shell + slot (`emit-cms-stream-prefix`, `emit-cms-stream-suffix`, `cms-stream-feed-slot`)
;;;; ZERO `(lisp ...)`, ZERO hardcoded HTML strings, ZERO hardcoded internal routes.

(cl:in-package #:mer-traversal-cms)

;;; Reusable `@ui-sdk/web` Workspace Components -------------------------------

(def-html cms-tree-children ((parent-id :i64) (visible-nodes (:list CmsNode))
                             (virtual-root :string) (depth :ufix))
  "Recursively emit `<ui-tree-item>` branches and leaves matching `pages.mojo::_emit_tree_children`."
  (when-html (<= depth (count visible-nodes))
    (each (node (list-children-of parent-id visible-nodes))
      (:ui-tree-item :data-href (cms-node-path (.id node) visible-nodes virtual-root)
                     :value (node-rel-path (.id node) visible-nodes)
        (:ui-tree-item-label
          (when-html (or (== (.kind node) "folder")
                         (> (count (list-children-of (.id node) visible-nodes)) 0))
            (:ui-tree-item-indicator))
          (:span (.title node)))
        (when-html (or (== (.kind node) "folder")
                       (> (count (list-children-of (.id node) visible-nodes)) 0))
          (:ui-tree-group
            (cms-tree-children (.id node) visible-nodes virtual-root (+ depth 1))))))))

(def-html cms-acl-select ((elem-id :string) (default-val :string))
  "Reusable Access Policy `<ui-field>` + `<ui-select>` used by Create & Edit forms."
  (:ui-field
    (:ui-field-label "Access Policy")
    (:ui-select :id elem-id :default-value default-val
      (:ui-select-trigger
        (:button :type "button" (:ui-select-value)))
      (:ui-select-content :hidden True
        (:ui-select-item :value "public" "Public")
        (:ui-select-item :value "members" "Members")
        (:ui-select-item :value "admin_only" "Admin only")))))

(def-html cms-new-node-dialog ((req (MerRequest :ctx)) (action-url :string))
  :capabilities (:runtime :identity)
  "Create wiki item `<ui-dialog>` with exact method+URI-bound `:csrf-req` hidden token."
  (:ui-dialog :id "cms-new-node-dialog"
    (:ui-dialog-trigger
      (:button :type "button" :data-variant "solid" "Add child"))
    (:ui-dialog-backdrop :hidden True)
    (:ui-dialog-content :hidden True
      (:ui-dialog-title "Create wiki item")
      (:ui-dialog-description "Add a nested folder or Markdown page persisted in SQL.")
      (:form :id "cms-new-node-form" :class "cms-dialog-form"
             :method "post" :csrf-req req :action action-url
        (:input :type "hidden" :name "kind" :value "page")
        (:input :type "hidden" :name "acl_preset" :value "public")
        (:ui-field :id "cms-new-title-field" :name "title"
          (:ui-field-label "Title")
          (:ui-input :id "cms-new-title-input"
            (:input :name "title" :placeholder "Page title" :required True)))
        (:ui-field :id "cms-new-slug-field" :name "slug"
          (:ui-field-label "Slug")
          (:ui-input :id "cms-new-slug-input"
            (:input :name "slug" :placeholder "url-slug" :required True)))
        (:div :class "cms-form-grid"
          (:ui-field
            (:ui-field-label "Kind")
            (:ui-select :id "cms-new-kind-select" :default-value "page"
              (:ui-select-trigger
                (:button :type "button" (:ui-select-value)))
              (:ui-select-content :hidden True
                (:ui-select-item :value "page" "Page")
                (:ui-select-item :value "folder" "Folder"))))
          (cms-acl-select "cms-new-acl-select" "public"))
        (:div :class "cms-dialog-actions"
          (:ui-dialog-close
            (:button :type "button" "Cancel"))
          (:ui-button
            (:button :type "submit" :data-variant "solid" "Create item")))))))

(def-html cms-child-cards ((children (:list CmsNode)) (all-visible (:list CmsNode)) (virtual-root :string))
  (when-html (> (count children) 0)
    (:div :class "cms-children-grid"
      (each (ch children)
        (:a :class "cms-child-card" :href (cms-node-path (.id ch) all-visible virtual-root)
          (:span :class "cms-child-card-title" (.title ch))
          (:p :class "cms-child-card-summary" (.summary ch))
          (:span :class "cms-meta-row" (.kind ch) " · rev #" (.current-rev ch)))))))

(def-html cms-recent-revs ((recent (:list CmsRecentRev)))
  (when-html (== (count recent) 0)
    (:p "No revisions recorded yet."))
  (when-html (> (count recent) 0)
    (:ul :class "cms-search-list"
      (each (rv recent)
        (:li
          (:a :href (.node-path rv) (.node-title rv))
          (:span :class "cms-meta-row"
            "rev #" (.rev-num rv) " by " (.author rv) " · " (.note rv) " (" (.created-at rv) ")"))))))

;;; Outer HTML5 Document Shell & Full Workspace Chrome Layouts ----------------

(def-layout cms-doc (&key req (title "") (page-id "") (csrf-token "") (flash-msg ""))
  (:doctype)
  (:html :lang "en"
    (:head
      (:meta :charset "utf-8")
      (:meta :name "viewport" :content "width=device-width, initial-scale=1")
      (ui-sdk-csp-meta :nonce (get req :csp-nonce))
      (:title title " · Mer Traversal CMS")
      (:link :rel "icon" :href "data:,")
      (web:vite-stylesheet "assets/styles/cms.css")
      (web:vite-script "assets/js/cms.ts" :nonce (get req :csp-nonce)))
    (:body :data-cms-page page-id
           :data-cms-csrf csrf-token
           :data-cms-flash flash-msg
           :data-cms-flash-tone (if (non-empty? flash-msg) "success" "info")
      :children)))

(def-layout cms-workspace (&key req (title "") (page-id "") (csrf-token "") (flash-msg "")
                                (username "") (roles-label "") (primary-role "guest")
                                (active-rel "") (search-query "") (virtual-root "")
                                (visible-nodes Nil))
  (cms-doc :req req :title title :page-id page-id :csrf-token csrf-token :flash-msg flash-msg
    (:a :class "cms-skip-link" :href "#cms-main-content" "Skip to main content")
    (:header :class "cms-header"
      (:div :class "cms-header-inner"
        (:div :class "cms-brand-group"
          (:a :class "cms-brand" :href (url-path req :home) "Mer Traversal CMS")
          (:nav :class "cms-top-links" :aria-label "Primary"
            (:a :href (cms-wiki-index-path virtual-root) "Wiki")
            (:a :href (url-path req :stream) "Live Feed")
            (:a :href (url-path req "cms:dashboard") "Admin CMS")))
        (:div :class "cms-header-controls"
          (:form :class "cms-search-form" :method "get" :action (url-path req :search) :role "search"
            (:ui-input :id "cms-search-input"
              (:input :type "search" :name "q" :value search-query
                      :placeholder "Search wiki..." :aria-label "Wiki search query"))
            (:ui-button
              (:button :type "submit" "Find pages")))
          (:div :class "cms-auth-bar"
            (:span :class "cms-role-badge" :data-role primary-role
              (when-html (non-empty? username)
                username " (" roles-label ")")
              (when-html (str-empty? username)
                "Guest"))
            (when-html (non-empty? username)
              (:form :method "post" :csrf-req req :action (url-path req :logout)
                (:ui-button
                  (:button :type "submit" "Sign out"))))
            (when-html (str-empty? username)
              (:ui-button
                (:a :href (url-path req :login) "Sign in")))))))
    (:div :class "cms-workspace"
      (:aside :class "cms-sidebar" :aria-label "Wiki navigation"
        (:div :class "cms-sidebar-header"
          (:h2 :class "cms-sidebar-title" "Wiki Tree"))
        (when-html (non-empty? active-rel)
          (:ui-tree :id "cms-nav-tree" :mode "none"
                    :default-expanded (default-expanded-csv visible-nodes)
                    :current active-rel
                    :expand-on-press "false"
                    :aria-label "Wiki navigation"
            (cms-tree-children 0 visible-nodes virtual-root 0)))
        (when-html (str-empty? active-rel)
          (:ui-tree :id "cms-nav-tree" :mode "none"
                    :default-expanded (default-expanded-csv visible-nodes)
                    :expand-on-press "false"
                    :aria-label "Wiki navigation"
            (cms-tree-children 0 visible-nodes virtual-root 0))))
      (:main :id "cms-main-content" :class "cms-main"
        (when-html (non-empty? flash-msg)
          (:p :role "status" :class "cms-meta-row" flash-msg))
        :children))
    (:ui-toast-region :data-agent-hidden True :id "cms-toasts"
      (:template
        (:ui-toast
          (:ui-toast-title)
          (:ui-toast-description))))
    (:ui-alert-dialog :data-agent-hidden True :id "agent-confirm-dialog" :aria-label "Confirm Action"
      (:ui-alert-dialog-backdrop :hidden True)
      (:ui-alert-dialog-content :hidden True
        (:ui-alert-dialog-title "Confirm Action")
        (:ui-alert-dialog-description :id "agent-confirm-description"
          "Confirm this action before continuing.")
        (:div :class "cms-dialog-actions"
          (:ui-alert-dialog-close
            (:button :type "button" "Cancel"))
          (:ui-alert-dialog-close :value "confirm"
            (:button :type "button" :data-variant "solid" "Confirm")))))))

;;; All 8 Full Workspace Pages (100% Verbatim Parity with `pages.mojo`) -------

(eff:def-const %empty-cms-nodes (:list CmsNode) Nil)

;; 1. Home (`/`)
(def-page cms-home-page
    (req (top-nodes (:list CmsNode)) (visible-nodes (:list CmsNode)) (recent (:list CmsRecentRev))
     &key (username "") (roles-label "") (primary-role "guest")
          (csrf-token "") (flash-msg "") (virtual-root ""))
  :capabilities (:runtime :identity)
  (cms-workspace :req req :title "Workspace" :page-id "home"
                 :csrf-token csrf-token :flash-msg flash-msg
                 :username username :roles-label roles-label :primary-role primary-role
                 :virtual-root virtual-root :visible-nodes visible-nodes
    (:div :class "cms-page-header"
      (:div
        (:h1 :class "cms-page-title" "Mer Traversal CMS")
        (:p :class "cms-meta-row"
          "Turso MVCC hierarchical wiki powered by @mpkgs/mer hybrid traversal, child-to-root ACLs, Data Protection identity sessions, and @ui-sdk/web."))
      (:div :class "cms-toolbar-row"
        (:ui-button
          (:a :data-variant "solid" :href (cms-wiki-index-path virtual-root) "Browse Wiki"))
        (:ui-button
          (:a :href (url-path req :stream) "Live SQL Feed"))))
    (cms-child-cards top-nodes visible-nodes virtual-root)
    (:section :class "cms-card"
      (:h2 "Recent Revisions")
      (cms-recent-revs recent))))

;; 2. Wiki Index (`/wiki/`)
(def-page cms-wiki-index-page
    (req (top-nodes (:list CmsNode)) (visible-nodes (:list CmsNode)) (can-edit :bool)
     &key (username "") (roles-label "") (primary-role "guest")
          (csrf-token "") (flash-msg "") (virtual-root ""))
  :capabilities (:runtime :identity)
  (cms-workspace :req req :title "Wiki" :page-id "wiki"
                 :csrf-token csrf-token :flash-msg flash-msg
                 :username username :roles-label roles-label :primary-role primary-role
                 :virtual-root virtual-root :visible-nodes visible-nodes
    (:div :class "cms-page-header"
      (:div
        (:h1 :class "cms-page-title" "Mer CMS Wiki")
        (:p :class "cms-meta-row" "Select any folder or Markdown page from the hierarchy."))
      (:div :class "cms-toolbar-row"
        (when-html can-edit
          (cms-new-node-dialog req (cms-wiki-root-view-path "@@new" virtual-root)))))
    (cms-child-cards top-nodes visible-nodes virtual-root)))

;; 3. Wiki Node (`/wiki/*traverse`)
(def-page cms-wiki-node-page
    (req (node CmsNode) (node-path :string) (lineage (:list CmsNode))
     (children (:list CmsNode)) (visible-nodes (:list CmsNode))
     (can-edit :bool) (can-delete :bool)
     &key (username "") (roles-label "") (primary-role "guest")
          (csrf-token "") (flash-msg "") (active-rel "") (virtual-root ""))
  (cms-workspace :req req :title (.title node) :page-id "wiki"
                 :csrf-token csrf-token :flash-msg flash-msg
                 :username username :roles-label roles-label :primary-role primary-role
                 :active-rel active-rel :virtual-root virtual-root :visible-nodes visible-nodes
    (:nav :aria-label "Breadcrumb"
      (:ol :class "cms-breadcrumbs"
        (:li (:a :href (cms-wiki-index-path virtual-root) "Wiki"))
        (each (item lineage)
          (:li (:a :href (cms-node-path (.id item) visible-nodes virtual-root) (.title item))))))
    (:div :class "cms-page-header"
      (:div
        (:h1 :class "cms-page-title" (.title node))
        (:div :class "cms-meta-row"
          (:span :class "cms-status-badge"
                 :data-status (if (node-published? node) "published" "draft")
            (if (node-published? node) "Published" "Draft"))
          (:span (.kind node) " · rev #" (.current-rev node) " · author: " (.author node) " · ACL: " (.acl-preset node))))
      (:div :class "cms-toolbar-row"
        (:ui-toolbar :aria-label "Page actions"
          (:ui-toolbar-link (:a :href node-path "View"))
          (when-html can-edit
            (:ui-toolbar-link (:a :href (cms-lineage-view-path lineage "@@edit" virtual-root) "Edit")))
          (:ui-toolbar-link (:a :href (cms-lineage-view-path lineage "@@history" virtual-root) "History"))
          (:ui-toolbar-separator)
          (:ui-toolbar-link (:a :href node-path "Permalink")))
        (when-html can-edit
          (cms-new-node-dialog req (cms-lineage-view-path lineage "@@new" virtual-root)))
        (when-html can-delete
          (:form :id "cms-delete-form" :method "post" :csrf-req req
                 :action (cms-lineage-view-path lineage "@@delete" virtual-root))
          (:ui-alert-dialog :id "cms-delete-dialog"
            (:ui-alert-dialog-trigger
              (:button :type "button" "Delete page"))
            (:ui-alert-dialog-backdrop :hidden True)
            (:ui-alert-dialog-content :hidden True
              (:ui-alert-dialog-title "Delete wiki item?")
              (:ui-alert-dialog-description
                "This permanently removes this item, its child pages, and revision history.")
              (:div :class "cms-dialog-actions"
                (:ui-alert-dialog-close
                  (:button :type "button" "Cancel"))
                (:ui-alert-dialog-close :value "confirm"
                                        :data-agent-confirm "Delete this item and any nested child pages"
                  (:button :type "button" :data-variant "destructive" "Delete forever"))))))))
    (:article :class "cms-card cms-prose"
      (markdown-prose (.body-md node)))
    (cms-child-cards children visible-nodes virtual-root)))

;; 4. Edit (`/wiki/<path>/@@edit`)
(def-page cms-edit-page
    (req (node CmsNode) (node-path :string) (edit-action :string) (visible-nodes (:list CmsNode))
     &key (username "") (roles-label "") (primary-role "guest")
          (csrf-token "") (flash-msg "") (active-rel "") (virtual-root ""))
  (cms-workspace :req req :title (cat "Edit " (.title node)) :page-id "edit"
                 :csrf-token csrf-token :flash-msg flash-msg
                 :username username :roles-label roles-label :primary-role primary-role
                 :active-rel active-rel :virtual-root virtual-root :visible-nodes visible-nodes
    (:div :class "cms-page-header"
      (:h1 :class "cms-page-title" "Edit: " (.title node)))
    (:form :id "cms-edit-form" :class "cms-editor-form cms-card"
           :method "post" :csrf-req req :action edit-action
      (:input :type "hidden" :name "published" :value (if (node-published? node) "1" "0"))
      (:input :type "hidden" :name "acl_preset" :value (.acl-preset node))
      (:div :class "cms-editor-meta-grid"
        (:ui-field :name "title"
          (:ui-field-label "Title")
          (:ui-input
            (:input :name "title" :value (.title node) :required True)))
        (:ui-field :name "summary"
          (:ui-field-label "Summary")
          (:ui-input
            (:input :name "summary" :value (.summary node)))))
      (:div :class "cms-editor-meta-grid"
        (:div :class "cms-switch-field"
          (:span "Published")
          (:ui-switch :id "cms-published-switch" :default-checked (node-published? node)
            (:ui-switch-thumb)))
        (cms-acl-select "cms-acl-select" (.acl-preset node)))
      (:ui-tabs :id "cms-editor-tabs" :default-value "write"
        (:ui-tabs-list :aria-label "Editor mode"
          (:ui-tabs-tab :value "write"
            (:button :type "button" "Write"))
          (:ui-tabs-tab :value "preview"
            (:button :type "button" "Preview")))
        (:ui-tabs-panel :value "write"
          (:ui-textarea :id "cms-edit-body"
            (:textarea :name "body_md" :aria-label "Markdown content" (.body-md node))))
        (:ui-tabs-panel :value "preview" :hidden True
          (:article :id "cms-markdown-preview" :class "cms-prose cms-preview-pane"
            (markdown-prose (.body-md node)))))
      (:ui-field :name "note"
        (:ui-field-label "Revision note")
        (:ui-input
          (:input :name "note" :placeholder "Describe your changes...")))
      (:div :class "cms-editor-actions"
        (:ui-button (:a :href node-path "Cancel"))
        (:ui-button (:button :type "submit" :data-variant "solid" "Save Revision"))))))

;; 5. History (`/wiki/<path>/@@history`)
(def-page cms-history-page
    (req (node CmsNode) (node-path :string) (restore-action :string)
     (revisions (:list CmsRevision)) (visible-nodes (:list CmsNode)) (can-edit :bool)
     &key (username "") (roles-label "") (primary-role "guest")
          (csrf-token "") (flash-msg "") (active-rel "") (virtual-root ""))
  (cms-workspace :req req :title (cat "History: " (.title node)) :page-id "history"
                 :csrf-token csrf-token :flash-msg flash-msg
                 :username username :roles-label roles-label :primary-role primary-role
                 :active-rel active-rel :virtual-root virtual-root :visible-nodes visible-nodes
    (:div :class "cms-page-header"
      (:h1 :class "cms-page-title" "Revision History: " (.title node))
      (:ui-button (:a :href node-path "Back to page")))
    (:ui-timeline :id "cms-history-timeline" :aria-label "Revision history"
      (each (rv revisions)
        (:ui-timeline-item :status (if (== (.rev-num rv) (.current-rev node)) "current" "complete")
                           :value (cat "rev-" (i64->string (.rev-num rv)))
          (:ui-timeline-marker)
          (:ui-timeline-connector)
          (:ui-timeline-title "Revision #" (.rev-num rv) " — " (.title rv))
          (:ui-timeline-time
            (:time :datetime (.created-at rv) (.created-at rv)))
          (:ui-timeline-description "Author: " (.author rv) " · " (.note rv))
          (when-html (and can-edit (not (== (.rev-num rv) (.current-rev node))))
            (:div :class "cms-timeline-actions"
              (:form :method "post" :csrf-req req :action restore-action
                (:input :type "hidden" :name "rev_num" :value (i64->string (.rev-num rv)))
                (:ui-button
                  (:button :type "submit" "Restore rev #" (.rev-num rv)))))))))))

;; 6. Search (`/search`)
(def-page cms-search-page
    (req (query :string) (hits (:list CmsSearchHit)) (visible-nodes (:list CmsNode))
     &key (username "") (roles-label "") (primary-role "guest")
          (csrf-token "") (flash-msg "") (virtual-root ""))
  :capabilities (:runtime :identity)
  (cms-workspace :req req :title "Search" :page-id "search"
                 :csrf-token csrf-token :flash-msg flash-msg
                 :username username :roles-label roles-label :primary-role primary-role
                 :search-query query :virtual-root virtual-root :visible-nodes visible-nodes
    (:div :class "cms-page-header"
      (:div
        (:h1 :class "cms-page-title"
          (when-html (non-empty? query) "Search results for \"" query "\"")
          (when-html (str-empty? query) "Search Wiki"))
        (:p :class "cms-meta-row" (count-i64 hits) " matching page(s)")))
    (when-html (== (count hits) 0)
      (:div :class "cms-card"
        (:p "No matching wiki pages found.")))
    (when-html (> (count hits) 0)
      (:ul :class "cms-search-list"
        (each (hit hits)
          (:li :class "cms-card"
            (:h2 (:a :href (.path hit) (.title (.node hit))))
            (:p (.summary (.node hit)))
            (:span :class "cms-meta-row"
              (.path hit) " · " (.kind (.node hit)) " · rev #" (.current-rev (.node hit)))))))))

;; 7. Login (`/login`)
(def-page cms-login-page
    (req (visible-nodes (:list CmsNode))
     &key (error-message "") (username "") (roles-label "") (primary-role "guest")
          (csrf-token "") (flash-msg "") (virtual-root ""))
  :capabilities (:runtime :identity)
  (cms-workspace :req req :title "Sign In" :page-id "login"
                 :csrf-token csrf-token :flash-msg flash-msg
                 :username username :roles-label roles-label :primary-role primary-role
                 :virtual-root virtual-root :visible-nodes visible-nodes
    (:div :class "cms-login-shell cms-card"
      (:h1 :class "cms-page-title" "Sign in")
      (when-html (non-empty? error-message)
        (:p :class "cms-error-banner" :role "alert" error-message))
      (:form :class "cms-login-form" :method "post" :action (url-path req :login)
        (:ui-field :name "username"
          (:ui-field-label "Username")
          (:ui-input
            (:input :name "username" :autocomplete "username" :required True)))
        (:ui-field :name "password"
          (:ui-field-label "Password")
          (:ui-password-input :name "password"
            (:input :type "password" :name "password" :autocomplete "current-password" :required True)
            (:ui-password-input-toggle
              (:button :type "button" :aria-label "Show password"))))
        (:ui-button
          (:button :type "submit" :data-variant "solid" "Sign in")))
      (:p :class "cms-meta-row"
        "Demo accounts: editor / Editor-Demo-1! (edit), admin / Admin-Demo-1! (all permissions), viewer / Viewer-Demo-1! (read-only)."))))

;; 8. Styled Workspace Error Page (`404` & `403`)
(def-page cms-error-page
    (req (status-code :u16) (heading :string) (detail :string) (requested-path :string)
     &key (username "") (roles-label "") (primary-role "guest") (virtual-root ""))
  :capabilities (:runtime :identity)
  (cms-workspace :req req :title (cat (u64->string (into status-code)) " " heading) :page-id "error"
                 :username username :roles-label roles-label :primary-role primary-role
                 :virtual-root virtual-root :visible-nodes %empty-cms-nodes
    (:section :class "cms-card"
      (:h1 :class "cms-page-title" (u64->string (into status-code)) " " heading)
      (:p :class "cms-error-banner" detail)
      (:p :class "cms-meta-row" "Requested path: " (:code requested-path))
      (when-html (== status-code 403)
        (:p "Sign in with an editor or admin account to unlock restricted folders and write actions."))
      (:div :class "cms-toolbar-row"
        (when-html (== status-code 403)
          (:ui-button
            (:a :data-variant "solid" :href (url-path req :login) "Sign in")))
        (:ui-button
          (:a :href (cms-wiki-index-path virtual-root) "Back to Wiki"))))))

;; 9. Admin CMS Workspace Shell (`/admin/cms/*`)
(def-page cms-admin-shell-page
    (req (title :string) (body-html :string) (visible-nodes (:list CmsNode))
     &key (username "") (roles-label "") (primary-role "guest")
          (csrf-token "") (flash-msg "") (virtual-root ""))
  :capabilities (:runtime :identity)
  (cms-workspace :req req :title title :page-id "admin-cms"
                 :csrf-token csrf-token :flash-msg flash-msg
                 :username username :roles-label roles-label :primary-role primary-role
                 :virtual-root virtual-root :visible-nodes visible-nodes
    (cms:cms-body body-html)))

;;; 10. HTTP-Streamed HTML5 DSD Suspense Document (`/stream`) -----------------

(def-html cms-stream-head ((req (MerRequest :ctx)))
  :capabilities (:runtime)
  (:head
    (:meta :charset "utf-8")
    (:meta :name "viewport" :content "width=device-width, initial-scale=1")
    (ui-sdk-csp-meta :nonce (get req :csp-nonce))
    (:title "Live SQL Feed · Mer Traversal CMS")
    (:link :rel "icon" :href "data:,")
    (web:vite-stylesheet "assets/styles/cms.css")
    (web:vite-script "assets/js/cms.ts" :nonce (get req :csp-nonce))))

(def-html cms-stream-header ((req (MerRequest :ctx)) (virtual-root :string))
  :capabilities (:runtime)
  (:header :class "cms-header"
    (:div :class "cms-header-inner"
      (:a :class "cms-brand" :href (url-path req :home) "Mer Traversal CMS")
      (:a :href (cms-wiki-index-path virtual-root) "Back to Wiki"))))

(def-html cms-stream-feed-slot ((recent (:list CmsRecentRev)))
  (:section :class "cms-card"
    (:h2 "Resolved Wiki Revision Feed")
    (cms-recent-revs recent)))

(def-fn build-cms-stream-doc
    (:constraints ((HasRuntime :r) (HasHtml :r))
     (req (MerRequest :ctx)) (virtual-root :string) (recent (:list CmsRecentRev))
     -> (html:SuspenseDocument :r))
  "Build declarative balanced HTML5 DSD Suspense document for `/stream` (zero manual `html-sink-*`)."
  (html-suspense
    (:html :lang "en"
      (cms-stream-head req)
      (:body :data-cms-page "stream"
        (cms-stream-header req virtual-root)
        (:main :class "cms-main"
          (:div :id "cms-suspense-host"
            (:template :shadowrootmode "open"
              (:slot :name "cms-feed"
                (:p :class "cms-meta-row" "Loading live SQL revisions...")))
            (:suspense-slots
              (:slot "cms-feed" (cms-stream-feed-slot recent)))))))))
