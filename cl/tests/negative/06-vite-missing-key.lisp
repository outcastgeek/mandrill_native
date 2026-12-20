;;;; Negative Proof #6: Missing Vite manifest logical key at macroexpansion time.
;;;;
;;;; Enforcing layer: `cl/effect_server_web/vite.lisp` -> `libmandrill_comptime_v1`
;;;; (`vite_resolve_url`) reading valid `fixture-static/manifest.json` (`"src/app.css"`).
;;;; Expected compile-time diagnostic substring: "VITE_ERR_MISSING_KEY"

(cl:defpackage #:mandrill-neg-06
  (:use #:cl))

(cl:in-package #:mandrill-neg-06)

;; Deliberate compile-time error: `"src/missing.css"` is absent from `fixture-static/manifest.json`.
(defun neg-06-missing-vite-asset ()
  (effect-server-web:vite-asset-url
   (namestring
    (merge-pathnames
     #P"fixture-static/"
     (make-pathname :name nil
                    :type nil
                    :defaults (or *compile-file-truename* *load-truename*))))
   "src/missing.css"))
