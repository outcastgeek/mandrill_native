;;;; ASDF system definition for `mandrill-ffi` — the sole package allowed to touch raw `cffi`.
;;;;
;;;; Exposes 100% zero-JSON `#[repr(C)]` bindings to `libmandrill_runtime` and
;;;; `libmandrill_comptime_v1` with load-time `MandrillAbiInfo` validation, thread-safe
;;;; reusable foreign scratch buffers, zero foreign-thread callbacks, and clean
;;;; `save-lisp-and-die` close/reopen lifecycle hooks.

(asdf:defsystem "mandrill-ffi"
  :description "Confined zero-JSON CFFI boundary to prebuilt Rust libmandrill_runtime and libmandrill_comptime_v1."
  :version "0.1.0"
  :license "Proprietary"
  :depends-on ("cffi"
               "babel"
               "alexandria"
               "mandrill-formal-kernels")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components ((:file "package")
               (:file "library")
               (:file "structs")
               (:file "abi-check")
               (:file "comptime")
               (:file "runtime")
               (:file "memory-pools")
               (:file "effect-ops")
               (:file "effect-concurrency")
               (:file "tokio")
               (:file "rayon")
               (:file "http")
               (:file "html")
               (:file "sql")
               (:file "identity")
               (:file "web")
               (:file "cms")
               (:file "otel")
               (:file "engines")))
