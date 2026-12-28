;;;; examples_cl/mer_hello/smoke-test.lisp — Flat zero-port MER Hello smoke test.

(in-package #:cl-user)

(unless (find-package '#:examples-bootstrap)
  (load (merge-pathnames #P"../bootstrap.lisp" (or *load-truename* *compile-file-truename*))))
(unless (find-package '#:mer-hello)
  (examples-bootstrap:load-app :mer-hello))

(defpackage #:mer-hello-smoke
  (:use #:cl)
  (:import-from #:mer-testing
   #:def-smoke-suite #:with-test-app #:test-get! #:test-recent-logs #:test-inflight-ops
   #:test-inflight-fibers #:assert-disabled-partitions #:expect-http)
  (:export #:run-hello-smoke))
(in-package #:mer-hello-smoke)

(def-smoke-suite run-hello-smoke ()
  (assert-disabled-partitions
   mer-hello:*hello-app* :sql :identity :cms :web :rayon)
  (assert (mer:mer-app-spec-server-config mer-hello:*hello-app*) ()
          "Expected declarative :server config on mer-hello:*hello-app*")
  (assert (mer:mer-app-spec-html-config mer-hello:*hello-app*) ()
          "Expected declarative :html config on mer-hello:*hello-app*")
  (with-test-app (app mer-hello:*hello-app*)
    (expect-http (test-get! app :home)
                 :status 200
                 :headers '(:content-type "text/html")
                 :body '("Hello from MER on SBCL + Coalton!"
                         "Zero-overhead MER on SBCL + Coalton + Rust regional memory."))
    (expect-http (test-get! app '(:hello :name "world"))
                 :status 200
                 :body "Hello, world!")
    (let ((logs (test-recent-logs app))
          (inflight (test-inflight-ops app))
          (fibers (test-inflight-fibers app)))
      (assert (search "hello requested for world" logs) ()
              "Expected CL log in test-recent-logs, got: ~S" logs)
      (assert (not (search "mandrill_runtime::event_ring" logs)) ()
              "Quiet default telemetry must not spam event_ring debug logs, got: ~S" logs)
      (assert (not (search "effect::fiber" logs)) ()
              "Quiet default telemetry must not spam effect::fiber debug logs, got: ~S" logs)
      (assert (and (search "ring_depth=" inflight) (search "in_flight=" inflight)) ()
              "Expected EventRing inflight TSV snapshot, got: ~S" inflight)
      (assert (and (listp fibers) (plusp (length fibers))) ()
              "Expected active CL fiber task snapshot via test-inflight-fibers, got: ~S" fibers)))
  (format t "[PASS] examples_cl/mer_hello smoke verification succeeded (HTTP 200 + OTel + 0 leaks)~%")
  (finish-output)
  t)
