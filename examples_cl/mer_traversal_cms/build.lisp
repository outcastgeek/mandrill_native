;;;; examples_cl/mer_traversal_cms/build.lisp
;;;; Standalone SBCL executable builder (`dist/bin/mer_traversal_cms`) with `--smoke` & `mer-cli`.

(in-package #:cl-user)

(defparameter *build-dir*
  (make-pathname :name nil :type nil :defaults (or *load-truename* *compile-file-truename*)))
(unless (find-package '#:mer-bootstrap)
  (load (merge-pathnames #P"../../cl/bootstrap.lisp" *build-dir*)))
(mer-bootstrap:load-app :mer-traversal-cms :app-dir *build-dir*)

(mer-cli:build-app-binary
 :name          "mer_traversal_cms"
 :cli-main      'mer-traversal-cms:cms-main
 :smoke-file    (merge-pathnames #P"smoke-test.lisp" *build-dir*)
 :smoke-fn      '(:mer-traversal-cms-smoke :run-cms-smoke)
 :db-env        "CMS_DB_URL"
 :default-db    "wiki.db"
 :default-smoke t)
