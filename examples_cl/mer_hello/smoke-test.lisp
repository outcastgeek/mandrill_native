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
              "Expected active CL fiber task snapshot via test-inflight-fibers, got: ~S" fibers))
    (assert (not (%filter-allows-debug-p app "effect::fiber")) ()
            "Quiet default must deny effect::fiber DEBUG")
    (assert (%filter-allows-info-p app "mer_hello") ()
            "Quiet default must allow mer_hello INFO")
    (let ((spans (%recent-spans app)))
      (assert (and (stringp spans) (search "mer_hello::hello" spans)) ()
              "Expected mer_hello::hello span in otel-recent-spans, got: ~S" spans))
    (%configure-tracing!
     app "warn,effect::fiber=debug,mandrill_runtime::event_ring=debug,effect_ring::access=info,mer_hello=info" t)
    (assert (%filter-allows-debug-p app "effect::fiber") ()
            "Opt-in verbose filter must allow effect::fiber DEBUG")
    (assert (%filter-allows-info-p app "effect_ring::access") ()
            "Opt-in verbose filter must allow effect_ring::access INFO")
    (expect-http (test-get! app '(:hello :name "ada")) :status 200 :body "Hello, ada!")
    (let ((vlogs (test-recent-logs app)))
      (assert (search "ring.access" vlogs) ()
              "Expected structured ring.access log under opt-in filter, got: ~S" vlogs)))
  (format t "[PASS] examples_cl/mer_hello smoke verification succeeded (HTTP 200 + OTel + 0 leaks)~%")
  (finish-output)
  t)
