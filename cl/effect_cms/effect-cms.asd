;;;; cl/effect_cms/effect-cms.asd
;;;;
;;;; Statically typed Coalton 0.2 interface over `maud`-free `crates/effect_cms`
;;;; (`crates/effect_html` `SharedHtml` + unstyled `@ui-sdk/web` components),
;;;; database-agnostic consumer capability typeclasses (`CmsStoreCapability`,
;;;; `CmsMediaCapability`), 3 customization tiers (default `@ui-sdk/web` pages,
;;;; `SharedHtml` overrides, and pure View-Model structs), reverse `CmsCapabilityCall`
;;;; settlement on SBCL `sb-thread` workers (ZERO Tokio -> SBCL callbacks!), and
;;;; declarative `mer-extension` integration for `cl/mer`.

(asdf:defsystem "effect-cms"
  :description "maud-free @ui-sdk/web CMS definitions, consumer capability typeclasses, 3-tier rendering surfaces, reverse EventRing capability completion, and cl/mer extension in SBCL 2.6 + Coalton 0.2."
  :version "0.1.0"
  :license "Proprietary"
  :depends-on ("coalton"
               "mandrill-formal-kernels"
               "mandrill-ffi"
               "effect"
               "effect-html"
               "effect-server-web"
               "babel"
               "alexandria")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components
  ((:file "package")
   (:file "definitions")
   (:file "capabilities")
   (:file "surfaces")
   (:file "content-seo")
   (:file "platform")
   (:file "mer-extension")))
