;;;; examples_cl/mer_traversal_cms/smoke-test.lisp
;;;;
;;;; Comprehensive zero-port in-process smoke suite for `examples_cl/mer_traversal_cms/`
;;;; (`mer-traversal-cms-smoke:run-cms-smoke`):
;;;;   - Reversible Turso MVCC migrations (`up` / `down` / `up`) + idempotent starter seed
;;;;   - `GET /` styled Vite workspace + recursive nav tree + zero `/wiki/admin` guest leak
;;;;   - `GET /static/*` Vite CSS & JS + ETag / `304 Not Modified`
;;;;   - `GET /wiki` -> `301 /wiki/` (preserving query string) & `GET /wiki/`
;;;;   - MultiView on `/wiki/docs/getting-started` (HTML, custom Markdown, JSON, `parent_id:null`, `X-VHM-Root`)
;;;;   - Guest ACL enforcement (`/wiki/admin/settings` -> `403`, `@@edit` -> `403`)
;;;;   - Auth (`401` invalid / `303` valid `editor`), full editor workflow (`@@new` -> `@@edit` -> `@@history` -> `@@restore` -> denied `@@delete` `403`), duplicate sibling `409`, tampered CSRF rejection
;;;;   - Live SQL `/search` (HTML + JSON + zero `admin_only` guest leak)
;;;;   - `admin` login -> `/wiki/admin/settings` `200` -> `@@delete` subtree `303` -> `404` -> `POST /logout`
;;;;   - `GET /stream` live SQL HTML5 DSD Suspense (`shadowrootmode`, `<slot name="cms-feed">`, `<div slot="cms-feed">`, `"Getting Started"`)
;;;;   - Custom `404` on `/missing` and `/wiki/does-not-exist`
;;;;   - Guaranteed 0-leak teardown (`MandrillShutdownReport`)

(in-package #:cl-user)

(unless (find-package '#:examples-bootstrap)
  (load (merge-pathnames #P"../bootstrap.lisp" (or *load-truename* *compile-file-truename*))))
(unless (find-package '#:mer-traversal-cms)
  (examples-bootstrap:load-app :mer-traversal-cms))

;;; Coalton Seed & DB Verification Helper (`#:mer-traversal-cms-smoke-ct`) ----

(mer:def-app-package #:mer-traversal-cms-smoke-ct
  (:local-nicknames (#:app #:mer-traversal-cms)))

(cl:in-package #:mer-traversal-cms-smoke-ct)

(mtest:def-effect-check verify-cms-seed ((pool sql:SqlPool))
  ;; Run starter seed twice to prove idempotency
  (app:seed-cms-data! pool)
  (app:seed-cms-data! pool)
  (node-cnt <- (sql:pool-query-one pool app:count-nodes))
  (assert-eq node-cnt 7 "Expected 7 seeded wiki nodes after idempotent seed-cms-data!")
  (nodes <- (sql:pool-query pool app:all-nodes))
  (assert-eq (count nodes) 7 "Expected all-nodes to return 7 rows")
  (revs <- (sql:pool-query pool app:recent-revs :limit 20))
  (assert-eq (count revs) 7 "Expected 7 initial seeded revisions in cms_revisions")
  (users <- (id:identity-list-users))
  (assert-eq (count users) 3 "Expected 3 seeded demo users (viewer, editor, admin)"))

;;; CL Smoke Test Runner (`#:mer-traversal-cms-smoke`) ------------------------

(defpackage #:mer-traversal-cms-smoke
  (:use #:cl)
  (:local-nicknames
   (#:cms  #:mer-traversal-cms)
   (#:ct   #:mer-traversal-cms-smoke-ct)
   (#:web  #:effect-server-web))
  (:import-from #:mer-testing
   #:def-smoke-suite #:def-smoke-check #:with-test-db
   #:test-get! #:test-post! #:test-call #:test-csrf! #:test-recent-logs #:test-inflight-ops
   #:test-inflight-fibers
   #:resp-status #:resp-header #:resp-header-alist #:resp-body
   #:assert-disabled-partitions #:assert-reversible-migrations! #:expect-http)
  (:export #:run-cms-smoke))

(in-package #:mer-traversal-cms-smoke)

(defun %extract-cookie-header (resp)
  "Extract all `name=value` cookie pairs from `Set-Cookie` response headers joined with `; `."
  (let ((pairs nil))
    (dolist (pair (resp-header-alist resp))
      (when (string-equal (car pair) "set-cookie")
        (let* ((raw (cdr pair))
               (semi (position #\; raw))
               (nv (string-trim '(#\Space #\Tab) (if semi (subseq raw 0 semi) raw))))
          (when (plusp (length nv))
            (push nv pairs)))))
    (format nil "~{~A~^; ~}" (nreverse pairs))))

(defun %recent-spans (app)
  (effect-ring:test-run-effect
   app
   (coalton:coalton
    (coalton:the (effect:Effect mer:MerEnv effect:RuntimeError coalton:String)
                 (effect-otel:otel-recent-spans)))))

(defun %filter-allows-debug-p (app target)
  (effect-ring:test-run-effect
   app
   (coalton:coalton
    (coalton:the (effect:Effect mer:MerEnv effect:RuntimeError coalton:Boolean)
                 (effect-otel:otel-filter-allows?
                  (coalton:lisp (coalton:-> coalton:String) () target)
                  effect-otel:OtelLogDebug)))))

(defun %filter-allows-info-p (app target)
  (effect-ring:test-run-effect
   app
   (coalton:coalton
    (coalton:the (effect:Effect mer:MerEnv effect:RuntimeError coalton:Boolean)
                 (effect-otel:otel-filter-allows?
                  (coalton:lisp (coalton:-> coalton:String) () target)
                  effect-otel:OtelLogInfo)))))

(defun %configure-tracing! (app filter trace-ring-p)
  (effect-ring:test-run-effect
   app
   (coalton:coalton
    (coalton:the (effect:Effect mer:MerEnv effect:RuntimeError coalton:Unit)
                 (effect-otel:otel-configure-tracing
                  (coalton:lisp (coalton:-> coalton:String) () filter)
                  (coalton:lisp (coalton:-> coalton:Boolean) () trace-ring-p))))))

(defun %form-body (&rest kv-pairs)
  "Encode key/value pairs as `application/x-www-form-urlencoded` (ASCII/URL-safe values)."
  (labels ((pct-encode (s)
             (with-output-to-string (out)
               (loop for ch across s
                     for code = (char-code ch) do
                       (cond
                         ((or (<= #.(char-code #\A) code #.(char-code #\Z))
                              (<= #.(char-code #\a) code #.(char-code #\z))
                              (<= #.(char-code #\0) code #.(char-code #\9))
                              (member ch '(#\- #\_ #\. #\~) :test #'char=))
                          (write-char ch out))
                         ((char= ch #\Space) (write-char #\+ out))
                         (t (format out "%~2,'0X" code)))))))
    (with-output-to-string (out)
      (loop for (k v) on kv-pairs by #'cddr
            for idx from 0 do
              (when (plusp idx) (write-char #\& out))
              (write-string (pct-encode k) out)
              (write-char #\= out)
              (write-string (pct-encode v) out)))))

(def-smoke-suite run-cms-smoke (&key db-path)
  (assert-disabled-partitions cms:*cms-app* :rayon)
  (assert (not (null (mer:mer-app-spec-server-config cms:*cms-app*))) ()
          "Expected :server config on *cms-app*")
  (assert (not (null (mer:mer-app-spec-html-config cms:*cms-app*))) ()
          "Expected :html config on *cms-app*")
  (let ((vite-css-url (web:asset-url "assets/styles/cms.css" cms:*cms-vite*))
        (vite-js-url  (web:asset-url "assets/js/cms.ts" cms:*cms-vite*)))
    (with-test-db (app pool cms:*cms-app*
                   :db-path db-path
                   :migrations cms:*cms-migrations*
                   :identity-signing-key "mer-traversal-cms-smoke-signing-key-32b")
      ;; 1. Reversible Turso MVCC migrations (up -> down -> up) + idempotent starter seed
      (def-smoke-check "Turso MVCC reversible migrations (up/down/up) & idempotent starter seed"
        (assert-reversible-migrations! app pool cms:*cms-migrations*)
        (test-call app #'ct:verify-cms-seed pool))

      ;; 2. GET / (Home workspace, Vite CSS/JS, recursive nav tree, zero /wiki/admin guest leak)
      (def-smoke-check "GET / styled Vite workspace & zero guest admin leak"
        (expect-http (test-get! app :home)
                     :status 200
                     :headers '(:x-mer-cms-tween "active"
                                :x-mer-renderer  "html")
                     :body (list "Mer Traversal CMS"
                                 "cms-nav-tree"
                                 vite-css-url
                                 vite-js-url
                                 "Getting Started")
                     :not-body '("/wiki/admin" "System Settings"))
        (assert (search "cms-request " (test-recent-logs app)) () "Expected CL log in test-recent-logs"))

      ;; 3. GET /static/* (Vite CSS & JS + ETag / 304 Not Modified)
      (def-smoke-check "GET /static/* Vite CSS & JS + ETag / 304 Not Modified"
        (let* ((css (expect-http (test-get! app vite-css-url)
                                 :status 200
                                 :headers '(:content-type "text/css"
                                            :etag         "\"")))
               (etag (resp-header css :etag)))
          (assert (and etag (plusp (length etag))) () "Expected non-empty ETag on Vite CSS")
          (expect-http (test-get! app vite-css-url :headers (list :if-none-match etag))
                       :status 304))
        (expect-http (test-get! app vite-js-url)
                     :status 200
                     :headers '(:content-type "javascript")))

      ;; 4. GET /wiki -> 301 /wiki/ (preserving query string) & GET /wiki/
      (def-smoke-check "GET /wiki -> 301 /wiki/ redirect & GET /wiki/ index"
        (expect-http (test-get! app "/wiki")
                     :status 301
                     :headers '(:location "/wiki/"))
        (expect-http (test-get! app "/wiki" :query "flash=hello")
                     :status 301
                     :headers '(:location "/wiki/?flash=hello"))
        (expect-http (test-get! app "/wiki/")
                     :status 200
                     :body '("Mer CMS Wiki" "Documentation" "Guides")
                     :not-body '("/wiki/admin" "Administration")))

      ;; 5. MultiView on /wiki/docs/getting-started (HTML, Markdown, JSON, parent_id:null, X-VHM-Root)
      (def-smoke-check "MultiView negotiation (HTML, custom Markdown, JSON, parent_id:null, X-VHM-Root)"
        (expect-http (test-get! app '(:wiki-traverse :traverse "docs/getting-started")
                                :headers '(:accept "text/html"))
                     :status 200
                     :headers '(:x-mer-renderer "html")
                     :body '("Getting Started" "cms-prose" "cms-breadcrumbs"))
        (expect-http (test-get! app '(:wiki-traverse :traverse "docs/getting-started")
                                :headers '(:accept "text/markdown"))
                     :status 200
                     :headers '(:content-type        "text/markdown"
                                :x-mer-renderer      "markdown"
                                :content-disposition "getting-started.md")
                     :body '("# Getting Started"
                             "- Site: Mer Traversal CMS"
                             "- Path: `/wiki/docs/getting-started`"))
        (expect-http (test-get! app '(:wiki-traverse :traverse "docs/getting-started")
                                :headers '(:accept "application/json"))
                     :status 200
                     :headers '(:content-type   "application/json"
                                :x-mer-renderer "json")
                     :body '("\"slug\":\"getting-started\""
                             "\"path\":\"/wiki/docs/getting-started\""
                             "\"site_name\":\"Mer Traversal CMS\""))
        (expect-http (test-get! app '(:wiki-traverse :traverse "docs")
                                :headers '(:accept "application/json"))
                     :status 200
                     :body '("\"slug\":\"docs\"" "\"parent_id\":null"))
        (expect-http (test-get! app '(:wiki-traverse :traverse "docs/getting-started")
                                :headers '(:accept "application/json" :x-vhm-root "/wiki"))
                     :status 200
                     :body '("\"virtual_root\":\"/wiki\""
                             "\"path\":\"/docs/getting-started\"")))

      ;; 6. Guest ACL enforcement
      (def-smoke-check "Guest ACL enforcement (403 on admin_only & @@edit)"
        (expect-http (test-get! app '(:wiki-traverse :traverse "admin/settings"))
                     :status 403
                     :headers '(:x-mer-exception-view "forbidden")
                     :body '("403 Access Forbidden" "Sign in"))
        (expect-http (test-get! app '(:wiki-traverse :traverse "docs/getting-started/@@edit"))
                     :status 403
                     :headers '(:x-mer-exception-view "forbidden")))

      ;; 7. Auth (401 invalid / 303 editor) + Editor workflow + tampered CSRF rejection
      (def-smoke-check "Editor login, CSRF protection, @@new, duplicate 409, @@edit, @@history, @@restore, denied @@delete"
        (expect-http (test-post! app :login
                                 :headers '(:content-type "application/x-www-form-urlencoded")
                                 :body (%form-body "username" "editor" "password" "Wrong-Pass-1!"))
                     :status 401
                     :body "Invalid username or password.")
        (let* ((login-resp (expect-http
                            (test-post! app :login
                                        :headers '(:content-type "application/x-www-form-urlencoded")
                                        :body (%form-body "username" "editor" "password" "Editor-Demo-1!"))
                            :status 303
                            :headers '(:location    "/wiki/"
                                       :x-mer-flash "Signed in as editor")))
               (editor-cookie (%extract-cookie-header login-resp)))
          (assert (plusp (length editor-cookie)) () "Expected Set-Cookie auth header on valid editor login")
          ;; Tampered CSRF token MUST be rejected
          (let ((tampered-resp
                  (test-post! app '(:wiki-traverse :traverse "docs/@@new")
                              :headers (list :cookie editor-cookie
                                             :host "cms.test"
                                             :origin "http://cms.test"
                                             :content-type "application/x-www-form-urlencoded")
                              :body (%form-body "slug" "bad-csrf" "title" "Bad CSRF"
                                                "kind" "page" "acl_preset" "public"
                                                "csrf_token" "tampered-token-value"))))
            (assert (member (resp-status tampered-resp) '(400 403)) ()
                    "Expected tampered CSRF to be rejected with 400/403, got ~D" (resp-status tampered-resp)))
          ;; Valid @@new child creation
          (let ((tok-new (test-csrf! app editor-cookie :post "/wiki/docs/@@new")))
            (expect-http
             (test-post! app '(:wiki-traverse :traverse "docs/@@new")
                         :headers (list :cookie editor-cookie
                                        :host "cms.test"
                                        :origin "http://cms.test"
                                        :content-type "application/x-www-form-urlencoded")
                         :body (%form-body "slug" "smoke-guide"
                                           "title" "Smoke Guide"
                                           "kind" "page"
                                           "acl_preset" "public"
                                           "csrf_token" tok-new))
             :status 303
             :headers '(:location    "/wiki/docs/smoke-guide"
                        :x-mer-flash "Created Smoke Guide"))
            ;; Duplicate sibling slug -> 409 Conflict
            (expect-http
             (test-post! app '(:wiki-traverse :traverse "docs/@@new")
                         :headers (list :cookie editor-cookie
                                        :host "cms.test"
                                        :origin "http://cms.test"
                                        :content-type "application/x-www-form-urlencoded")
                         :body (%form-body "slug" "smoke-guide"
                                           "title" "Duplicate Smoke Guide"
                                           "kind" "page"
                                           "acl_preset" "public"
                                           "csrf_token" tok-new))
             :status 409))
          ;; GET @@edit & POST @@edit -> rev #2
          (expect-http (test-get! app '(:wiki-traverse :traverse "docs/smoke-guide/@@edit")
                                  :headers (list :cookie editor-cookie))
                       :status 200
                       :headers '(:x-mer-view "edit")
                       :body '("cms-edit-form" "cms-published-switch" "cms-editor-tabs"))
          (let ((tok-edit (test-csrf! app editor-cookie :post "/wiki/docs/smoke-guide/@@edit")))
            (expect-http
             (test-post! app '(:wiki-traverse :traverse "docs/smoke-guide/@@edit")
                         :headers (list :cookie editor-cookie
                                        :host "cms.test"
                                        :origin "http://cms.test"
                                        :content-type "application/x-www-form-urlencoded")
                         :body (%form-body "title" "Smoke Guide Updated"
                                           "summary" "Updated summary"
                                           "body_md" "# Updated Body"
                                           "acl_preset" "public"
                                           "published" "1"
                                           "note" "Second revision"
                                           "csrf_token" tok-edit))
             :status 303
             :headers '(:location    "/wiki/docs/smoke-guide"
                        :x-mer-flash "Saved rev #2")))
          ;; GET @@history & POST @@restore rev #1 -> rev #3
          (expect-http (test-get! app '(:wiki-traverse :traverse "docs/smoke-guide/@@history")
                                  :headers (list :cookie editor-cookie))
                       :status 200
                       :body '("cms-history-timeline" "Revision #2" "Revision #1" "Restore rev #1"))
          (let ((tok-restore (test-csrf! app editor-cookie :post "/wiki/docs/smoke-guide/@@restore")))
            (expect-http
             (test-post! app '(:wiki-traverse :traverse "docs/smoke-guide/@@restore")
                         :headers (list :cookie editor-cookie
                                        :host "cms.test"
                                        :origin "http://cms.test"
                                        :content-type "application/x-www-form-urlencoded")
                         :body (%form-body "rev_num" "1" "csrf_token" tok-restore))
             :status 303
             :headers '(:location    "/wiki/docs/smoke-guide"
                        :x-mer-flash "Restored rev #1")))
          (expect-http (test-get! app '(:wiki-traverse :traverse "docs/smoke-guide")
                                  :headers (list :cookie editor-cookie))
                       :status 200
                       :body '("Smoke Guide" "rev #3"))
          ;; Editor denied @@delete (403 Forbidden)
          (let ((tok-del (test-csrf! app editor-cookie :post "/wiki/docs/smoke-guide/@@delete")))
            (expect-http
             (test-post! app '(:wiki-traverse :traverse "docs/smoke-guide/@@delete")
                         :headers (list :cookie editor-cookie
                                        :host "cms.test"
                                        :origin "http://cms.test"
                                        :content-type "application/x-www-form-urlencoded")
                         :body (%form-body "csrf_token" tok-del))
             :status 403
             :headers '(:x-mer-exception-view "forbidden")))))

      ;; 8. Live SQL /search (HTML + JSON + zero admin_only guest leak)
      (def-smoke-check "Live SQL /search (HTML + JSON + zero admin_only guest leak)"
        (expect-http (test-get! app :search :query "q=Settings" :headers '(:accept "text/html"))
                     :status 200
                     :not-body '("System Settings" "/wiki/admin/settings"))
        (expect-http (test-get! app :search :query "q=Settings" :headers '(:accept "application/json"))
                     :status 200
                     :body "\"total\":0"
                     :not-body "System Settings")
        (expect-http (test-get! app :search :query "q=Getting" :headers '(:accept "application/json"))
                     :status 200
                     :headers '(:content-type "application/json" :x-mer-renderer "json")
                     :body '("\"query\":\"Getting\"" "\"slug\":\"getting-started\"")))

      ;; 9. Admin login -> /wiki/admin/settings 200 -> @@delete subtree -> 404 -> logout
      (def-smoke-check "Admin login, /wiki/admin/settings 200, @@delete subtree -> 404, & logout"
        (let* ((admin-login (expect-http
                             (test-post! app :login
                                         :headers '(:content-type "application/x-www-form-urlencoded")
                                         :body (%form-body "username" "admin" "password" "Admin-Demo-1!"))
                             :status 303
                             :headers '(:location "/wiki/")))
               (admin-cookie (%extract-cookie-header admin-login)))
          (assert (plusp (length admin-cookie)) () "Expected Set-Cookie auth header on valid admin login")
          (expect-http (test-get! app '(:wiki-traverse :traverse "admin/settings")
                                  :headers (list :cookie admin-cookie))
                       :status 200
                       :body '("System Settings" "cms-delete-dialog"))
          (let ((tok-del (test-csrf! app admin-cookie :post "/wiki/docs/smoke-guide/@@delete")))
            (expect-http
             (test-post! app '(:wiki-traverse :traverse "docs/smoke-guide/@@delete")
                         :headers (list :cookie admin-cookie
                                        :host "cms.test"
                                        :origin "http://cms.test"
                                        :content-type "application/x-www-form-urlencoded")
                         :body (%form-body "csrf_token" tok-del))
             :status 303
             :headers '(:location "/wiki/docs" :x-mer-flash "Deleted")))
          (expect-http (test-get! app '(:wiki-traverse :traverse "docs/smoke-guide")
                                  :headers (list :cookie admin-cookie))
                       :status 404
                       :headers '(:x-mer-exception-view "notfound"))
          (let ((tok-out (test-csrf! app admin-cookie :post :logout)))
            (expect-http
             (test-post! app :logout
                         :headers (list :cookie admin-cookie
                                        :host "cms.test"
                                        :origin "http://cms.test"
                                        :content-type "application/x-www-form-urlencoded")
                         :body (%form-body "csrf_token" tok-out))
             :status 303
             :headers '(:location "/login")))))

      ;; 10. GET /stream live SQL HTML5 DSD Suspense
      (def-smoke-check "GET /stream live SQL HTML5 DSD Suspense"
        (expect-http (test-get! app :stream)
                     :status 200
                     :body '("<template shadowrootmode=\"open\">"
                             "<slot name=\"cms-feed\">"
                             "<div slot=\"cms-feed\">"
                             "Resolved Wiki Revision Feed"
                             "Getting Started")))

      ;; 11. Custom 404 on /missing and /wiki/does-not-exist
      (def-smoke-check "Custom 404 on /missing & /wiki/does-not-exist"
        (expect-http (test-get! app "/missing")
                     :status 404
                     :headers '(:x-mer-exception-view "notfound")
                     :body "404 Page Not Found")
        (expect-http (test-get! app '(:wiki-traverse :traverse "does-not-exist"))
                     :status 404
                     :headers '(:x-mer-exception-view "notfound")
                     :body "404 Page Not Found"))

      ;; 12. Live Mounted `cms:mer-extension` at `/admin/cms` (Sitemap, RBAC, Datastar SSE, 422 Rehydration, Turso CRUD)
      (def-smoke-check "Live mounted /admin/cms extension (sitemap, RBAC, widgets, Datastar SSE, 422, Turso CRUD)"
        ;; Public sitemap index
        (expect-http (test-get! app "/admin/cms/sitemap.xml" :headers '(:host "cms.test"))
                     :status 200
                     :body '("<sitemapindex" "cms.test/sitemap-pages.xml"))
        ;; Unauthenticated access fails closed
        (assert (member (resp-status (test-get! app "/admin/cms")) '(401 403)))
        (assert (= (resp-status (test-get! app "/admin/cms/pages")) 401))
        ;; Viewer without CMS claims gets 403
        (let* ((v-login  (test-post! app :login
                                     :headers '(:content-type "application/x-www-form-urlencoded")
                                     :body (%form-body "username" "viewer" "password" "Viewer-Demo-1!")))
               (v-cookie (%extract-cookie-header v-login)))
          (assert (= (resp-status (test-get! app "/admin/cms/pages" :headers (list :cookie v-cookie))) 403)))
        ;; Editor gets dashboard, list, Datastar SSE search, new form widgets, 422 validation, create, detail, edit, update — but denied delete!
        (let* ((e-login  (test-post! app :login
                                     :headers '(:content-type "application/x-www-form-urlencoded")
                                     :body (%form-body "username" "editor" "password" "Editor-Demo-1!")))
               (e-cookie (%extract-cookie-header e-login)))
          (expect-http (test-get! app "/admin/cms" :headers (list :cookie e-cookie))
                       :status 200
                       :body '("<!DOCTYPE html>" "cms-workspace" "CMS Dashboard" "Wiki Pages"))
          (let ((list-resp (test-get! app "/admin/cms/pages" :headers (list :cookie e-cookie))))
            (expect-http list-resp
                         :status 200
                         :body '("<!DOCTYPE html>" "cms-workspace" "Getting Started" "Filter"
                                 "data-cms-part=\"breadcrumb\""))
            (assert (not (search "common.filter" (resp-body list-resp)))))
          (let ((acl-resp (test-get! app "/admin/cms/pages" :query "acl=public" :headers (list :cookie e-cookie))))
            (expect-http acl-resp
                         :status 200
                         :body '("Getting Started" "data-state=\"active\""))
            (assert (not (search "Administration" (resp-body acl-resp)))))
          (let* ((srch-resp (test-get! app "/admin/cms/pages" :query "search=Architecture" :headers (list :cookie e-cookie)))
                 (srch-body (resp-body srch-resp))
                 (sec-pos   (search "data-cms-part=\"list-section\"" srch-body)))
            (expect-http srch-resp
                         :status 200
                         :body '("Architecture"))
            (assert sec-pos)
            (assert (not (search "Getting Started" srch-body :start2 sec-pos))))
          (expect-http (test-get! app "/admin/cms/pages" :query "patch=replace" :headers (list :cookie e-cookie))
                       :status 200
                       :body '("datastar-patch-elements"))
          (expect-http (test-get! app "/admin/cms/pages/new" :headers (list :cookie e-cookie))
                       :status 200
                       :body '("<!DOCTYPE html>" "cms-workspace" "<ui-input" "<ui-select" "<ui-textarea" "<ui-checkbox"))
          ;; Missing CSRF rejected
          (assert (= (resp-status
                      (test-post! app "/admin/cms/pages"
                                  :headers (list :cookie e-cookie :host "cms.test" :origin "http://cms.test"
                                                 :content-type "application/x-www-form-urlencoded")
                                  :body (%form-body "title" "No Csrf" "slug" "no-csrf")))
                     403))
          ;; Valid CSRF + missing title -> 422 rehydrated form
          (let ((csrf-create (test-csrf! app e-cookie :post "/admin/cms/pages")))
            (expect-http
             (test-post! app "/admin/cms/pages"
                         :headers (list :cookie e-cookie :host "cms.test" :origin "http://cms.test"
                                        :x-csrf-token csrf-create
                                        :content-type "application/x-www-form-urlencoded")
                         :body (%form-body "title" "" "slug" "bad-page"))
             :status 422
             :body "Title is required")
            ;; Valid CSRF + valid payload -> 303 & persisted in Turso
            (expect-http
             (test-post! app "/admin/cms/pages"
                         :headers (list :cookie e-cookie :host "cms.test" :origin "http://cms.test"
                                        :x-csrf-token csrf-create
                                        :content-type "application/x-www-form-urlencoded")
                         :body (%form-body "title" "Admin Created Page" "slug" "admin-created-page"
                                           "kind" "page" "acl_preset" "public"
                                           "summary" "Created via CMS" "body_md" "# Hello CMS"))
             :status 303))
          ;; Detail & Edit form on created page
          (expect-http (test-get! app "/admin/cms/pages/admin-created-page" :headers (list :cookie e-cookie))
                       :status 200
                       :body '("Admin Created Page" "Created via CMS"))
          (expect-http (test-get! app "/admin/cms/pages/admin-created-page/edit" :headers (list :cookie e-cookie))
                       :status 200
                       :body '("Admin Created Page"))
          ;; Update via POST -> 303
          (let ((csrf-upd (test-csrf! app e-cookie :post "/admin/cms/pages/admin-created-page")))
            (expect-http
             (test-post! app "/admin/cms/pages/admin-created-page"
                         :headers (list :cookie e-cookie :host "cms.test" :origin "http://cms.test"
                                        :x-csrf-token csrf-upd
                                        :content-type "application/x-www-form-urlencoded")
                         :body (%form-body "title" "Admin Updated Page" "acl_preset" "public"))
             :status 303))
          ;; Editor denied delete (lacks cms:pages:delete)
          (let ((csrf-del (test-csrf! app e-cookie :post "/admin/cms/pages/admin-created-page/delete")))
            (assert (= (resp-status
                        (test-post! app "/admin/cms/pages/admin-created-page/delete"
                                    :headers (list :cookie e-cookie :host "cms.test" :origin "http://cms.test"
                                                   :x-csrf-token csrf-del)))
                       403))))
        ;; Admin deletes the page cleanly -> 303 -> 404
        (let* ((a-login  (test-post! app :login
                                     :headers '(:content-type "application/x-www-form-urlencoded")
                                     :body (%form-body "username" "admin" "password" "Admin-Demo-1!")))
               (a-cookie (%extract-cookie-header a-login))
               (csrf-del (test-csrf! app a-cookie :post "/admin/cms/pages/admin-created-page/delete")))
          (expect-http
           (test-post! app "/admin/cms/pages/admin-created-page/delete"
                       :headers (list :cookie a-cookie :host "cms.test" :origin "http://cms.test"
                                      :x-csrf-token csrf-del))
           :status 303)
          (assert (= (resp-status
                      (test-get! app "/admin/cms/pages/admin-created-page" :headers (list :cookie a-cookie)))
                     404))))

      ;; 13. Verify quiet SRE logging defaults & live EventRing in-flight snapshot
      (def-smoke-check "Quiet SRE logging defaults & EventRing in-flight snapshot"
        (expect-http (test-get! app "/wiki/docs/getting-started") :status 200)
        (let ((logs (test-recent-logs app))
              (inflight (test-inflight-ops app))
              (fibers (test-inflight-fibers app)))
          (assert (search "cms-request /wiki/docs/getting-started" logs) ()
                  "Expected CL cms-request log in CMS logs, got: ~S" logs)
          (assert (not (search "mandrill_runtime::event_ring" logs)) ()
                  "Quiet default telemetry must not spam event_ring debug logs, got: ~S" logs)
          (assert (not (search "effect::fiber" logs)) ()
                  "Quiet default telemetry must not spam effect::fiber debug logs, got: ~S" logs)
          (assert (and (search "ring_depth=" inflight) (search "in_flight=" inflight)) ()
                  "Expected EventRing inflight TSV snapshot, got: ~S" inflight)
          (assert (and (listp fibers) (plusp (length fibers))) ()
                  "Expected active CL fiber task snapshot via test-inflight-fibers, got: ~S" fibers))
        (assert (not (%filter-allows-debug-p app "effect::fiber")) ()
                "Quiet default must deny effect::fiber DEBUG")
        (assert (%filter-allows-info-p app "mer_traversal_cms") ()
                "Quiet default must allow mer_traversal_cms INFO")
        (let ((spans (%recent-spans app)))
          (assert (and (stringp spans) (search "mer_traversal_cms::http" spans)) ()
                  "Expected mer_traversal_cms::http span in otel-recent-spans, got: ~S" spans))
        (%configure-tracing!
         app "warn,effect::fiber=debug,mandrill_runtime::event_ring=debug,effect_ring::access=info,mer_traversal_cms=info" t)
        (assert (%filter-allows-debug-p app "effect::fiber") ()
                "Opt-in verbose filter must allow effect::fiber DEBUG")
        (assert (%filter-allows-info-p app "effect_ring::access") ()
                "Opt-in verbose filter must allow effect_ring::access INFO")
        (expect-http (test-get! app "/wiki/docs/getting-started") :status 200)
        (let ((vlogs (test-recent-logs app)))
          (assert (search "ring.access" vlogs) ()
                  "Expected structured ring.access log under opt-in filter, got: ~S" vlogs)))))
  (format t "[PASS] examples_cl/mer_traversal_cms full 1:1 parity smoke suite succeeded (0 leaks)~%")
  (finish-output)
  t)
