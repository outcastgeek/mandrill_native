;;;; cl/effect_server_web/effect-server-web.asd
;;;;
;;;; Declarative Layer-1 web security (`CSP`/`HSTS`/`CORS`), compile-time Vite
;;;; manifest verification (`libmandrill_comptime_v1`), path-safe `FileRange`/`ETag`
;;;; static serving, Prometheus exposition, and Rust-backed `PinnedCatalog` /
;;;; `LocalizedCatalog` i18n with compile-time `MessageContract` validation.
;;;;
;;;; ZERO `cl-locale`, ZERO `cl-gettext`, ZERO direct `cffi` outside `cl/mandrill_ffi`.

(asdf:defsystem "effect-server-web"
  :description "Layer-1 web security (CSP/HSTS/CORS), compile-time Vite manifest verification, FileRange/ETag static serving, Prometheus counters/scrape, and Rust-backed PinnedCatalog i18n in SBCL 2.6 + Coalton 0.2."
  :version "0.1.0"
  :license "Proprietary"
  :depends-on ("coalton"
               "mandrill-formal-kernels"
               "mandrill-ffi"
               "effect"
               "effect-server"
               "babel"
               "alexandria")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components
  ((:file "package")
   (:file "security")
   (:file "vite")
   (:file "i18n-macros")
   (:file "i18n")
   (:file "subsystems")))
