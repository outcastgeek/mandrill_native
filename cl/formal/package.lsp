;;;; cl/formal/package.lsp
;;;;
;;;; Shared ACL2 package definitions for executable guard-verified kernels
;;;; (`"MANDRILL-FORMAL-KERNELS"`) and proof-only inductive system models
;;;; (`"MANDRILL-FORMAL-MODELS"`). Uses ONLY pre-certified ACL2 8.7 core symbols.

(in-package "ACL2")

(include-book "std/portcullis" :dir :system)
(include-book "centaur/fty/portcullis" :dir :system)

(defpkg "MANDRILL-FORMAL-KERNELS"
  (union-eq *acl2-exports*
            *common-lisp-symbols-from-main-lisp-package*))

(defpkg "MANDRILL-FORMAL-MODELS"
  (union-eq *acl2-exports*
            (union-eq *common-lisp-symbols-from-main-lisp-package*
                      '(std::define
                        std::defrule
                        std::b*
                        fty::defprod
                        fty::deftagsum
                        fty::defenum
                        fty::deflist
                        fty::defalist))))
