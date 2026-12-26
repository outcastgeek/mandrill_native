;;;; examples_cl/full_stack_cafe/package.lisp
;;;;
;;;; Application package for Full-Stack Cafe using `mer:def-app-package`.

(mer:def-app-package #:full-stack-cafe
  :context CafeRootResource
  (:import-from #:coalton/math/integral #:quot #:rem))
