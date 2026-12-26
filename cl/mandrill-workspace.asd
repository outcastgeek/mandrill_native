;;;; Umbrella ASDF workspace definition for `mer-cl` (SBCL 2.6.11 + Coalton 0.2 + zero-JSON CFFI).
;;;;
;;;; Locked to Quicklisp dist `2026-11-29` core libraries (`cffi`, `babel`, `alexandria`,
;;;; `coalton`, `named-readtables`). Zero redundant third-party CL runtime libraries.

(asdf:defsystem "mandrill-workspace"
  :description "Umbrella ASDF workspace for the SBCL + Coalton Effect/MER server framework over libmandrill_runtime."
  :version "0.1.0"
  :license "Proprietary"
  :depends-on ("mandrill-formal-kernels"
               "mandrill-ffi"
               "effect"
               "effect-tokio"
               "effect-rayon"
               "effect-otel"
               "effect-html"
               "effect-sql"
               "effect-server"
               "effect-server-identity"
               "effect-server-web"
               "effect-ring"
               "effect-cms"
               "mer")
  :components ())

(asdf:defsystem "mandrill-workspace/tests"
  :description "Umbrella verification and negative compile-fail test suite for mandrill-workspace."
  :version "0.1.0"
  :license "Proprietary"
  :depends-on ("mandrill-workspace")
  :pathname "tests/"
  :serial t
  :components ((:file "effect-tests")
               (:file "ring-tests")
               (:file "subsystems-cl-tests")
               (:file "mer-tests")
               (:file "formal-conformance-tests")))
