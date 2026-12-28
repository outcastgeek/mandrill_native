;;;; cl/effect_server_web/vite.lisp
;;;;
;;;; Compile-time Vite `manifest.json` macros backed strictly by host-only
;;;; `libmandrill_comptime_v1` (`mandrill-ffi:vite-resolve-full-url` / `vite-read-asset`).
;;;; Missing keys fail at macroexpansion time with `VITE_ERR_MISSING_KEY` (Negative Proof #6).

(in-package #:effect-server-web-internal)

(eval-when (:compile-toplevel :load-toplevel :execute)

  (defstruct (vite-manifest-spec
              (:constructor make-vite-manifest-spec
                  (&key name (static-dir "") (url-prefix "") (entry-count 0))))
    (name nil :type symbol)
    (static-dir "" :type string)
    (url-prefix "" :type string)
    (entry-count 0 :type (integer 0 *)))

  (defvar *vite-manifests* (make-hash-table :test 'eq))
  (defvar *active-vite-manifest* nil)

  (defun find-vite-manifest (name) (gethash name *vite-manifests*))

  (defun %vite-error (error-code fmt &rest args)
    (error 'mandrill-ffi:mandrill-vite-compile-error
           :error-code error-code
           :diagnostic (apply #'format nil fmt args)))

  (defun %resolve-manifest-spec (target label)
    (let ((spec (cond
                  ((vite-manifest-spec-p target) target)
                  ((symbolp target) (or (find-vite-manifest target)
                                        (and (boundp target)
                                             (vite-manifest-spec-p (symbol-value target))
                                             (symbol-value target))))
                  (t nil))))
      (unless spec
        (%vite-error mandrill-ffi:+comptime-vite-err-missing-file+
                     "VITE_ERR_MISSING_FILE: unknown Vite manifest ~S in ~A" target label))
      spec))

  (defun vite-manifest-url-prefix (manifest-or-name)
    "Return the configured URL prefix string of MANIFEST-OR-NAME."
    (vite-manifest-spec-url-prefix (%resolve-manifest-spec manifest-or-name "vite-manifest-url-prefix")))

  (defun vite-manifest-static-dir (manifest-or-name)
    "Return the resolved static directory path of MANIFEST-OR-NAME."
    (vite-manifest-spec-static-dir (%resolve-manifest-spec manifest-or-name "vite-manifest-static-dir")))

  (defun %coerce-comptime-string (expr label)
    (let ((val (cond
                 ((stringp expr) expr)
                 ((keywordp expr) (string-downcase (symbol-name expr)))
                 (t (handler-case (eval expr)
                      (error (c)
                        (%vite-error mandrill-ffi:+comptime-vite-err-invalid-args+
                                     "VITE_ERR_INVALID_ARGS: failed to evaluate compile-time ~A ~S: ~A"
                                     label expr c)))))))
      (unless (and (stringp val) (plusp (length val)))
        (%vite-error mandrill-ffi:+comptime-vite-err-invalid-args+
                     "VITE_ERR_INVALID_ARGS: compile-time ~A must be a non-empty string, got ~S"
                     label val))
      val))

  (defun %coerce-optional-prefix (url-prefix)
    (cond
      ((null url-prefix) "")
      ((stringp url-prefix) url-prefix)
      (t (%coerce-comptime-string url-prefix "url-prefix"))))

  (defun %manifest-pathname (dir-str)
    (let* ((len (length dir-str))
           (with-slash (if (and (plusp len) (char= (char dir-str (1- len)) #\/))
                           dir-str
                           (concatenate 'string dir-str "/"))))
      (merge-pathnames #P"manifest.json" (pathname with-slash))))

  (defun %register-vite-manifest! (name static-dir url-prefix entry-count)
    (let ((spec (make-vite-manifest-spec
                 :name name :static-dir static-dir
                 :url-prefix url-prefix :entry-count entry-count)))
      (setf (gethash name *vite-manifests*) spec
            *active-vite-manifest* spec)
      spec))

  (defun %emit-vite-manifest-registration (name dir-str prefix-str entry-count export-opt)
    (effect-internal:maybe-wrap-export
     export-opt (list name)
     `(eval-when (:compile-toplevel :load-toplevel :execute)
        (%register-vite-manifest! ',name ,dir-str ,prefix-str ,entry-count)
        (defparameter ,name (find-vite-manifest ',name)))))

  (defun %resolve-dir-and-prefix (target explicit-prefix)
    (let ((spec (cond
                  ((vite-manifest-spec-p target) target)
                  ((symbolp target) (find-vite-manifest target))
                  (t nil))))
      (if spec
          (values (vite-manifest-spec-static-dir spec)
                  (if (and explicit-prefix (plusp (length explicit-prefix)))
                      explicit-prefix
                      (vite-manifest-spec-url-prefix spec)))
          (values (%coerce-comptime-string target "static-dir")
                  (or explicit-prefix "")))))

  (defun resolve-system-subpath (system-name rel-path)
    "Resolve REL-PATH relative to `(asdf:system-source-directory SYSTEM-NAME)` as a namestring.
     Accepts both string (`\"full-stack-cafe\"`) and keyword (`:full-stack-cafe`) system names."
    (let* ((sys-name (%coerce-comptime-string system-name "system"))
           (rel-str  (%coerce-comptime-string rel-path "rel-path"))
           (sys-dir  (or (ignore-errors (asdf:system-source-directory sys-name))
                         (%vite-error mandrill-ffi:+comptime-vite-err-invalid-args+
                                      "VITE_ERR_INVALID_ARGS: unknown ASDF system ~S" sys-name))))
      (namestring (merge-pathnames (pathname rel-str) sys-dir))))

  (defun resolve-static-file-size (system-name rel-path)
    "Resolve exact byte size of REL-PATH inside ASDF system SYSTEM-NAME at compile time."
    (let* ((full (resolve-system-subpath system-name rel-path))
           (tru  (or (probe-file full)
                     (%vite-error mandrill-ffi:+comptime-vite-err-missing-file+
                                  "VITE_ERR_MISSING_FILE: missing static asset ~A" full))))
      (with-open-file (in tru :direction :input :element-type '(unsigned-byte 8))
        (file-length in))))

  (defun resolve-vite-asset-comptime (static-dir-or-manifest logical-key &key (url-prefix ""))
    "Verify `<STATIC-DIR>/manifest.json`, resolve LOGICAL-KEY, and normalize+join URL-PREFIX in Rust."
    (let ((key-str (%coerce-comptime-string logical-key "logical-key"))
          (pfx-str (%coerce-optional-prefix url-prefix)))
      (multiple-value-bind (dir-str effective-prefix)
          (%resolve-dir-and-prefix static-dir-or-manifest pfx-str)
        (mandrill-ffi:vite-resolve-full-url dir-str effective-prefix key-str))))

  (defun resolve-vite-relative-url (static-dir-or-manifest logical-key)
    "Verify `<STATIC-DIR>/manifest.json` and resolve LOGICAL-KEY to its raw manifest asset path via Rust."
    (let ((key-str (%coerce-comptime-string logical-key "logical-key")))
      (multiple-value-bind (dir-str _prefix)
          (%resolve-dir-and-prefix static-dir-or-manifest "")
        (declare (ignore _prefix))
        (mandrill-ffi:vite-resolve-url dir-str key-str))))

  (defun %resolve-active-asset-url (logical-key manifest)
    (let ((target (cond
                    (manifest (or (and (symbolp manifest) (find-vite-manifest manifest)) manifest))
                    (*active-vite-manifest* *active-vite-manifest*)
                    (t (%vite-error
                        mandrill-ffi:+comptime-vite-err-missing-file+
                        "VITE_ERR_MISSING_FILE: no active Vite manifest declared via def-vite-manifest before resolving ~S"
                        logical-key)))))
      (resolve-vite-asset-comptime target logical-key)))

  (defun %expand-vite-html-nodes (sink-var nodes)
    (let* ((pkg (find-package "EFFECT-HTML-INTERNAL"))
           (fn-sym (and pkg (find-symbol "COMPILE-HTML-SEQUENCE" pkg))))
      (unless (and fn-sym (fboundp fn-sym))
        (error "vite-stylesheet / vite-script require system `effect-html` to be loaded"))
      (funcall (symbol-function fn-sym) sink-var nodes)))

  (defun %expand-vite-stylesheet (sink-var args)
    (unless (and (consp args) (evenp (length (rest args))))
      (error "vite-stylesheet expects `(vite-stylesheet logical-key [:manifest m])`, got ~S" args))
    (let ((logical-key (first args))
          (manifest nil))
      (loop for (k v) on (rest args) by #'cddr do
        (case k
          (:manifest (setf manifest v))
          (otherwise (error "Unknown vite-stylesheet option ~S (allowed: :manifest)" k))))
      (let ((href (%resolve-active-asset-url logical-key manifest)))
        (%expand-vite-html-nodes sink-var `((:link :rel "stylesheet" :href ,href))))))

  (defun %expand-vite-script (sink-var args)
    (unless (and (consp args) (evenp (length (rest args))))
      (error "vite-script expects `(vite-script logical-key [:nonce expr] [:type \"module\"] [:manifest m])`, got ~S" args))
    (let ((logical-key (first args))
          (nonce nil)
          (script-type "module")
          (manifest nil))
      (loop for (k v) on (rest args) by #'cddr do
        (case k
          (:nonce    (setf nonce v))
          (:type     (setf script-type (if (keywordp v) (string-downcase (symbol-name v)) v)))
          (:manifest (setf manifest v))
          (otherwise (error "Unknown vite-script option ~S (allowed: :nonce :type :manifest)" k))))
      (let ((src (%resolve-active-asset-url logical-key manifest)))
        (%expand-vite-html-nodes
         sink-var
         (list `(:script :type ,script-type :nonce ,nonce :src ,src)))))))

(defmacro system-subpath (system-name rel-path)
  "Compile-time resolve REL-PATH inside ASDF system SYSTEM-NAME into an absolute path string."
  (resolve-system-subpath system-name rel-path))

(defmacro static-file-size (system-name rel-path)
  "Compile-time resolve exact byte size of REL-PATH inside ASDF system SYSTEM-NAME."
  (resolve-static-file-size system-name rel-path))

(defmacro def-vite-manifest (name &rest args)
  "Declare and compile-time verify `<DIR>/manifest.json` via `libmandrill_comptime_v1`.
   ONE canonical keyword syntax:
     (def-vite-manifest *cafe-vite* :dir \"public/static/\" :system :full-stack-cafe :url-prefix \"/static\")"
  (unless (and (symbolp name) (not (keywordp name)))
    (%vite-error mandrill-ffi:+comptime-vite-err-invalid-args+
                 "VITE_ERR_INVALID_ARGS: def-vite-manifest name must be a non-keyword symbol, got ~S"
                 name))
  (unless (and args (keywordp (first args)) (evenp (length args)))
    (%vite-error mandrill-ffi:+comptime-vite-err-invalid-args+
                 "VITE_ERR_INVALID_ARGS: def-vite-manifest expects keyword plist `(:dir ... [:system ...] [:url-prefix ...])`, got ~S"
                 args))
  (let ((static-dir nil)
        (url-prefix "")
        (system nil)
        (export :auto))
    (loop for (k v) on args by #'cddr do
      (case k
        (:dir        (setf static-dir v))
        (:url-prefix (setf url-prefix v))
        (:system     (setf system v))
        (:export     (setf export v))
        (otherwise
         (%vite-error mandrill-ffi:+comptime-vite-err-invalid-args+
                      "VITE_ERR_INVALID_ARGS: unknown def-vite-manifest option ~S (allowed: :dir :system :url-prefix :export)" k))))
    (unless static-dir
      (%vite-error mandrill-ffi:+comptime-vite-err-invalid-args+
                   "VITE_ERR_INVALID_ARGS: def-vite-manifest ~S requires :dir" name))
    (let* ((dir-str (if system
                        (resolve-system-subpath system static-dir)
                        (%coerce-comptime-string static-dir "static-dir")))
           (prefix-str (%coerce-optional-prefix url-prefix)))
      (unless (probe-file (%manifest-pathname dir-str))
        (%vite-error mandrill-ffi:+comptime-vite-err-missing-file+
                     "VITE_ERR_MISSING_FILE: missing manifest.json in static-dir ~A" dir-str))
      (let ((entry-count (mandrill-ffi:vite-read-asset
                          dir-str 0 mandrill-ffi:+comptime-vite-kind-count+)))
        (%register-vite-manifest! name dir-str prefix-str entry-count)
        (%emit-vite-manifest-registration name dir-str prefix-str entry-count export)))))

(defmacro vite-asset-url (static-dir logical-key &key (url-prefix ""))
  "Resolve LOGICAL-KEY inside `<STATIC-DIR>/manifest.json` at macroexpansion time via Rust."
  (resolve-vite-asset-comptime static-dir logical-key
                               :url-prefix (%coerce-optional-prefix url-prefix)))

(defmacro asset-url (logical-key &optional manifest)
  "Resolve LOGICAL-KEY at macroexpansion time against MANIFEST or the active manifest via Rust."
  (%resolve-active-asset-url logical-key manifest))

(defmacro with-vite-manifest ((static-dir-or-manifest &key (url-prefix "")) &body body)
  "Lexically bind STATIC-DIR-OR-MANIFEST for nested `(asset-url ...)` forms."
  (multiple-value-bind (dir-str prefix-str)
      (%resolve-dir-and-prefix static-dir-or-manifest (%coerce-optional-prefix url-prefix))
    `(macrolet ((asset-url (logical-key &optional manifest)
                  (if manifest
                      (resolve-vite-asset-comptime
                       (or (and (symbolp manifest) (find-vite-manifest manifest)) manifest)
                       logical-key)
                      (resolve-vite-asset-comptime ,dir-str logical-key :url-prefix ,prefix-str))))
       ,@body)))

(effect-internal:defmacro! vite-stylesheet (&rest args)
  "Emit a compile-time-verified `<link rel=\"stylesheet\" href=\"...\">` component for a Vite asset."
  `(coalton:fn (,g!sink) ,(%expand-vite-stylesheet g!sink args)))

(effect-internal:defmacro! vite-script (&rest args)
  "Emit a compile-time-verified `<script type=\"module\" [nonce=\"...\"] src=\"...\">` component for a Vite asset."
  `(coalton:fn (,g!sink) ,(%expand-vite-script g!sink args)))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (let* ((html-pkg (find-package "EFFECT-HTML-INTERNAL"))
         (reg-sym  (and html-pkg (find-symbol "REGISTER-HTML-EXPANDER" html-pkg))))
    (when (and reg-sym (fboundp reg-sym))
      (funcall (symbol-function reg-sym) 'vite-stylesheet #'%expand-vite-stylesheet)
      (funcall (symbol-function reg-sym) 'vite-script #'%expand-vite-script))))
