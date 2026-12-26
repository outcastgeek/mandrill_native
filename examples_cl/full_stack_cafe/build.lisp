;;;; examples_cl/full_stack_cafe/build.lisp
;;;;
;;;; Standalone production binary builder for `dist/bin/full_stack_cafe`
;;;; (`:coalton-release`, `--smoke`, and explicit `mer-cli` dispatch).

(in-package #:cl-user)

(defparameter *build-dir*
  (make-pathname :name nil :type nil :defaults (or *load-truename* *compile-file-truename*)))
(unless (find-package '#:examples-bootstrap)
  (load (merge-pathnames #P"../bootstrap.lisp" *build-dir*)))
(examples-bootstrap:load-app :full-stack-cafe)

(mer-cli:build-app-binary
 :name       "full_stack_cafe"
 :cli-main   'full-stack-cafe:cafe-main
 :smoke-file (merge-pathnames #P"smoke-test.lisp" *build-dir*)
 :smoke-fn   '(:full-stack-cafe-smoke :run-all-cafe-smoke-tests)
 :db-env     "CAFE_DB_URL"
 :default-db "cafe.db"
 :compress   t)
