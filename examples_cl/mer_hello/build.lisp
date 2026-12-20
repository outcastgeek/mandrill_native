;;;; examples_cl/mer_hello/build.lisp
;;;; Standalone SBCL executable builder (`dist/bin/mer_hello`) with `--smoke` & `mer-cli`.

(in-package #:cl-user)

(defparameter *build-dir*
  (make-pathname :name nil :type nil :defaults (or *load-truename* *compile-file-truename*)))
(unless (find-package '#:mer-bootstrap)
  (load (merge-pathnames #P"../../cl/bootstrap.lisp" *build-dir*)))
(mer-bootstrap:load-app :mer-hello :app-dir *build-dir*)

(mer-cli:build-app-binary
 :name          "mer_hello"
 :app           mer-hello:*hello-app*
 :smoke-file    (merge-pathnames #P"smoke-test.lisp" *build-dir*)
 :smoke-fn      '(:mer-hello-smoke :run-hello-smoke)
 :default-smoke t)
