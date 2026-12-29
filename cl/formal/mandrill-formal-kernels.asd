;;;; cl/formal/mandrill-formal-kernels.asd
;;;;
;;;; Pure ANSI Common Lisp ASDF system compiling the ACL2 guard-verified
;;;; executable kernels under `cl/formal/kernels/` directly into SBCL native
;;;; code with ZERO ACL2 runtime dependency (0 bytes of ACL2 in `dist/bin/*`).

(asdf:defsystem "mandrill-formal-kernels"
  :description "ACL2 guard-verified pure CL kernels compiled natively in SBCL with zero ACL2 runtime dependency."
  :version "0.1.0"
  :depends-on ()
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :perform (asdf:load-op :after (op c)
             (declare (ignore op c))
             (when (or (find-package "ACL2") (find-package "ACL2-USER"))
               (error "Forbidden ACL2 runtime package detected in SBCL production image!"))
             (let ((pkg (find-package "MANDRILL-FORMAL-KERNELS")))
               (unless pkg
                 (error "MANDRILL-FORMAL-KERNELS package missing after load"))
               (do-external-symbols (sym pkg)
                 (unless (or (fboundp sym) (boundp sym) (macro-function sym))
                   (error "Unbound exported formal kernel symbol: ~S" sym)))))
  :components
  ((:file "kernel-compat")
   (:file "kernels/lifecycle-kernel")
   (:file "kernels/acl-kernel")
   (:file "kernels/topo-sort-kernel")
   (:file "kernels/budget-kernel")
   (:file "kernels/ffi-runtime-kernel")
   (:file "kernels/identity-policy-kernel")
   (:file "kernels/ffi-buffer-handle-kernel")
   (:file "kernels/tracing-filter-kernel")
   (:file "kernels/telemetry-policy-kernel")
   (:file "kernels/event-ring-telemetry-kernel")
   (:file "kernels/budget-config-kernel")
   (:file "kernels/cache-accounting-kernel")
   (:file "kernels/cron-policy-kernel")
   (:file "kernels/json-codec-kernel")
   (:file "kernels/server-config-kernel")
   (:file "kernels/web-policy-kernel")
   (:file "kernels/sql-config-kernel")
   (:file "kernels/identity-workflows-kernel")
   (:file "kernels/html-security-kernel")
   (:file "kernels/cms-domain-kernel")
   (:file "kernels/effect-engines-kernel")
   (:file "kernels/fiber-span-context-kernel")
   (:file "kernels/observability-policy-kernel")))
