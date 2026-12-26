;;;; cl/effect_html/effect-html.asd
;;;;
;;;; Statically typed Coalton 0.2 + Hygienic CL macro HTML5/SVG/DSD Suspense/
;;;; Datastar v1 SSE and `@ui-sdk/web` component library mirroring
;;;; `crates/effect_html`. All HTML escaping, tag/attribute/URL sanitization,
;;;; regional buffering (`REGION_HTML`), DSD Suspense, and Datastar SSE framing
;;;; delegate strictly to `mandrill-ffi:html-*` -> `crates/effect_html::HtmlSink`,
;;;; and all JSON serialization delegates strictly to `effect:JsonEncode` +
;;;; Rust `JsonWriter`.

(asdf:defsystem "effect-html"
  :description "Compile-time-validated typed HTML5/SVG/DSD Suspense/Datastar v1 SSE and @ui-sdk/web components backed strictly by crates/effect_html::HtmlSink."
  :version "0.1.0"
  :depends-on ("coalton"
               "mandrill-formal-kernels"
               "mandrill-ffi"
               "effect")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components
  ((:file "package")
   (:file "types")
   (:file "macros")
   (:file "ui-sdk")
   (:file "security")))
