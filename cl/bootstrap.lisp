;;;; cl/bootstrap.lisp
;;;;
;;;; Shared Quicklisp, ASDF, optional `:coalton-release` FASL isolation, and
;;;; workspace source-registry bootstrap (`#:mer-bootstrap`) for CL examples,
;;;; build scripts, and smoke tests.

(cl:in-package #:cl-user)

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:unless (cl:find-package '#:mer-bootstrap)
    (cl:defpackage #:mer-bootstrap
      (:use #:cl)
      (:export
       #:*workspace-root*
       #:init-workspace
       #:load-app))))

(in-package #:mer-bootstrap)

(defparameter *workspace-root*
  (let* ((this-file (or *load-truename* *compile-file-truename*))
         (cl-dir (when this-file
                   (make-pathname :name nil :type nil :defaults this-file))))
    (if cl-dir
        (truename (merge-pathnames #P"../" cl-dir))
        (truename #P"./")))
  "Resolved repository root directory containing `cl/` and `examples_cl/`.")

(defun %ensure-quicklisp ()
  (unless (find-package '#:ql)
    (let ((ql (or (sb-ext:posix-getenv "QUICKLISP_SETUP")
                  (namestring (merge-pathnames #P"quicklisp/setup.lisp" (user-homedir-pathname))))))
      (when (and ql (probe-file ql))
        (load ql :verbose nil :print nil)))))

(defun %maybe-enable-coalton-release (release)
  (let ((want-release (or release
                          (string-equal (or (sb-ext:posix-getenv "COALTON_ENV") "") "release"))))
    (when want-release
      (pushnew :coalton-release *features*)
      (asdf:initialize-output-translations
       '(:output-translations
         (t ("/tmp/mandrill-coalton-release-fasls" :implementation))
         :ignore-inherited-configuration)))
    want-release))

(defun init-workspace (&key (repo-root *workspace-root*) extra-dirs (release nil))
  "Initialize Quicklisp, ASDF, optional `:coalton-release` FASL isolation, and
   the `cl/` workspace source registry (plus any EXTRA-DIRS). Returns REPO-ROOT."
  (%ensure-quicklisp)
  (require :asdf)
  (%maybe-enable-coalton-release release)
  (let* ((root (truename (pathname repo-root)))
         (cl-tree (merge-pathnames #P"cl/" root))
         (dir-entries (loop for d in extra-dirs
                            when d collect `(:directory ,(truename (pathname d))))))
    (asdf:initialize-source-registry
     `(:source-registry
       (:tree ,cl-tree)
       ,@dir-entries
       :inherit-configuration))
    root))

(defun load-app (system-name &key (repo-root *workspace-root*) app-dir extra-dirs
                                  (release nil) (verbose nil) (force nil))
  "Bootstrap workspace ASDF registry (including optional APP-DIR / EXTRA-DIRS) and
   load ASDF SYSTEM-NAME."
  (let* ((dirs (if app-dir (cons app-dir extra-dirs) extra-dirs))
         (root (init-workspace :repo-root repo-root :extra-dirs dirs :release release)))
    (asdf:load-system system-name :verbose verbose :force force)
    root))
