;;;; examples_cl/ring_hello/smoke-test.lisp — Zero-port + live Ring Hello smoke verification.

(in-package #:cl-user)

(unless (find-package '#:examples-bootstrap)
  (load (merge-pathnames #P"../bootstrap.lisp" (or *load-truename* *compile-file-truename*))))
(unless (find-package '#:ring-hello)
  (examples-bootstrap:load-app :ring-hello))

(defpackage #:ring-hello-smoke
  (:use #:cl)
  (:import-from #:effect-ring
   #:with-test-server #:get! #:post! #:request! #:expect-http #:resp-header
   #:test-recent-logs #:test-inflight-ops #:test-inflight-fibers)
  (:export #:run-ring-hello-smoke))

(in-package #:ring-hello-smoke)

(defun run-ring-hello-smoke ()
  (with-test-server (srv ring-hello:*ring-hello-app*
                         :budget (ring-hello:ring-hello-budget)
                         :telemetry (ring-hello:ring-hello-telemetry)
                         :routes ring-hello:*ring-hello-routes*)
    ;; 1. HTML home page with reverse-generated links, custom middleware, X-Headers, & X-Request-ID
    (let ((r-home (expect-http (get! srv :home)
                               :status 200
                               :headers '(:content-type "text/html"
                                          :x-powered-by "mandrill-effect-ring"
                                          :x-content-type-options "nosniff"
                                          :x-frame-options "DENY"
                                          :x-xss-protection "0"
                                          :cache-control "no-cache, no-store, must-revalidate"
                                          :x-ring-uri "/")
                               :body '("Hello from pure Ring Spec 1.5.1 on SBCL + Coalton!"
                                       "/hello/world"
                                       "/events"))))
      (let ((rid (resp-header r-home :x-request-id)))
        (assert (and (stringp rid) (> (length rid) 16)) () "Expected generated X-Request-ID")))
    ;; 2. Path capture + query string + default-charset + content-length + ETag / 304 + CL->Rust log capture
    (let ((r1 (expect-http (get! srv '(:greet :who "Ada") :query "greeting=Bonjour")
                           :status 200
                           :headers '(:content-type "text/plain; charset=utf-8"
                                      :content-length "13")
                           :body "Bonjour, Ada!")))
      (let ((logs (test-recent-logs srv))
            (inflight (test-inflight-ops srv))
            (fibers (test-inflight-fibers srv)))
        (assert (search "greet requested for Ada" logs) ()
                "Expected CL log in test-recent-logs, got: ~S" logs)
        (assert (not (search "mandrill_runtime::event_ring" logs)) ()
                "Quiet default telemetry must not spam event_ring debug logs, got: ~S" logs)
        (assert (not (search "effect::fiber" logs)) ()
                "Quiet default telemetry must not spam effect::fiber debug logs, got: ~S" logs)
        (assert (and (search "ring_depth=" inflight) (search "in_flight=" inflight)) ()
                "Expected EventRing inflight TSV snapshot, got: ~S" inflight)
        (assert (and (listp fibers) (plusp (length fibers))) ()
                "Expected active CL fiber task snapshot via test-inflight-fibers, got: ~S" fibers))
      (let ((etag (resp-header r1 :etag)))
        (assert (and (stringp etag) (plusp (length etag))) () "Expected strong ETag")
        (expect-http (get! srv '(:greet :who "Ada")
                           :query "greeting=Bonjour"
                           :headers (list (cons "If-None-Match" etag)))
                     :status 304)))
    ;; 3. HEAD body suppression via `wrap-head`
    (let ((hr (request! srv :head '(:greet :who "Ada"))))
      (expect-http hr :status 200)
      (assert (zerop (length (effect-ring:resp-body hr))) () "HEAD must suppress body"))
    ;; 4. JSON schema body decode + regional JsonWriter response
    (expect-http (post! srv :echo
                        :headers '(:content-type "application/json")
                        :body "{\"message\":\"ring works\",\"repeat\":2}")
                 :status 201
                 :headers '(:content-type "application/json")
                 :body '("\"echo\":\"ring works\"" "\"count\":2" "\"method\":\"POST\""))
    ;; 5. Validation error -> structured JSON 400 via `wrap-json-response`
    (expect-http (post! srv :echo
                        :headers '(:content-type "application/json")
                        :body "{\"message\":\"\"}")
                 :status 400
                 :headers '(:content-type "application/json")
                 :body "\"error\":\"missing_message\"")
    ;; 6. Scoped `:context "/api"` middleware + nested params + method override + X-Request-ID echo
    (expect-http (post! srv "/api/profile"
                        :query "user[name]=Ada"
                        :headers '(:x-http-method-override "PATCH"
                                   :x-request-id "smoke-cid-1"))
                 :status 200
                 :headers '(:x-api-scope "v1"
                            :x-request-id "smoke-cid-1"
                            :x-profile-cid "smoke-cid-1"
                            :x-effective-method "PATCH")
                 :body "profile:Ada")
    ;; 7. Request size limit (`wrap-request-size-limit` -> 413 Payload Too Large)
    (expect-http (post! srv :echo
                        :headers '(:content-length "999999" :content-type "application/json")
                        :body "{}")
                 :status 413)
    ;; 8. SSE stream response
    (expect-http (get! srv :events)
                 :status 200
                 :headers '(:content-type "text/event-stream" :cache-control "no-cache")
                 :body '("event: ready" "data: ring-sse-online" "data: done"))
    ;; 9. 404 & 405 Method Not Allowed
    (expect-http (get! srv "/missing") :status 404)
    (expect-http (post! srv :health) :status 405 :headers '(:allow "GET")))
  (format t "[PASS] examples_cl/ring_hello smoke verification succeeded (pure Ring + Fast-Twitch extras + 0 leaks)~%")
  (finish-output)
  t)

(unless (or (member :mandrill-skip-smoke-autorun *features* :test #'eq)
            (let ((v (sb-ext:posix-getenv "MANDRILL_SKIP_SMOKE_AUTORUN")))
              (and v (plusp (length v)))))
  (run-ring-hello-smoke))
