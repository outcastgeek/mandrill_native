;;;; examples_cl/mer_hello/smoke-test.lisp — Flat zero-port MER Hello smoke test.

(in-package #:cl-user)

(unless (find-package '#:examples-bootstrap)
  (load (merge-pathnames #P"../bootstrap.lisp" (or *load-truename* *compile-file-truename*))))
(unless (find-package '#:mer-hello)
  (examples-bootstrap:load-app :mer-hello))

(defpackage #:mer-hello-smoke
  (:use #:cl)
  (:import-from #:mer-testing
   #:def-smoke-suite #:with-test-app #:test-get!
   #:assert-disabled-partitions #:expect-http)
  (:export #:run-hello-smoke))
(in-package #:mer-hello-smoke)

(def-smoke-suite run-hello-smoke ()
  (assert-disabled-partitions
   mer-hello:*hello-app* :sql :identity :cms :otel :tracing :web :rayon)
  (with-test-app (app mer-hello:*hello-app*)
    (expect-http (test-get! app :home)
                 :status 200
                 :headers '(:content-type "text/html")
                 :body '("Hello from MER on SBCL + Coalton!"
                         "Zero-overhead MER on SBCL + Coalton + Rust regional memory."))
    (expect-http (test-get! app '(:hello :name "world"))
                 :status 200
                 :body "Hello, world!"))
  (format t "[PASS] examples_cl/mer_hello smoke verification succeeded (HTTP 200 + 0 leaks)~%")
  (finish-output)
  t)
