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
  :components
  ((:file "kernel-compat")
   (:file "kernels/lifecycle-kernel")
   (:file "kernels/acl-kernel")
   (:file "kernels/topo-sort-kernel")
   (:file "kernels/budget-kernel")
   (:file "kernels/ffi-runtime-kernel")
   (:file "kernels/identity-policy-kernel")
   (:file "kernels/ffi-buffer-handle-kernel")))
