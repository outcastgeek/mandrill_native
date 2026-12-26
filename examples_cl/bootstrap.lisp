;;;; examples_cl/bootstrap.lisp
;;;;
;;;; Shared Quicklisp, ASDF, optional `:coalton-release` FASL isolation, and
;;;; workspace source-registry bootstrap (`#:examples-bootstrap`) for example apps.
;;;;
;;;; All paths are derived from this file's location so the bootstrap works from
;;;; any checkout path without machine-specific configuration. The underlying
;;;; Quicklisp/ASDF/native-library setup remains owned by `cl/bootstrap.lisp` and
;;;; the existing `mandrill-ffi` CFFI boundary.

(cl:in-package #:cl-user)

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:unless (cl:find-package '#:examples-bootstrap)
    (cl:defpackage #:examples-bootstrap
      (:use #:cl)
      (:export
       #:*workspace-root*
       #:*examples-root*
       #:init-workspace
       #:load-app))))

(cl:in-package #:examples-bootstrap)

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:require :asdf)
  (cl:defparameter *bootstrap-source-file*
    (or *load-truename* *compile-file-truename*)
    "Pathname of this bootstrap file.")
  (cl:defparameter *examples-root*
    (cl:truename
     (cl:make-pathname :name cl:nil :type cl:nil :defaults *bootstrap-source-file*))
    "Resolved `examples_cl/` directory containing the example applications.")
  (cl:defparameter *workspace-root*
    (cl:truename (cl:merge-pathnames #P"../" *examples-root*))
    "Resolved repository root directory containing `cl/` and `examples_cl/`.")
  (cl:unless (cl:find-package '#:mer-bootstrap)
    (cl:load (cl:merge-pathnames #P"../cl/bootstrap.lisp" *examples-root*)
             :verbose cl:nil :print cl:nil)))

(cl:defun %example-app-dirs ()
  "Discover every immediate example application directory containing an `.asd` file."
  (let* ((asds (directory (merge-pathnames #P"*/*.asd" *examples-root*)))
         (dirs (mapcar (lambda (asd)
                         (make-pathname :name cl:nil :type cl:nil :defaults asd))
                       asds)))
    (remove-duplicates dirs :key #'namestring :test #'equal :from-end cl:t)))

(cl:defun init-workspace (&key (repo-root *workspace-root*) extra-dirs (release nil))
  "Initialize Quicklisp, ASDF, optional `:coalton-release` FASL isolation, and the
   source registry for `cl/`, every `examples_cl/*` application, and any EXTRA-DIRS.
   Returns REPO-ROOT."
  (mer-bootstrap:init-workspace
   :repo-root repo-root
   :extra-dirs (append (%example-app-dirs)
                       (when extra-dirs extra-dirs))
   :release release))

(cl:defun load-app (system-name &key (repo-root *workspace-root*) app-dir extra-dirs
                                  (release nil) (verbose nil) (force nil))
  "Bootstrap the workspace registry (including `examples_cl/`, optional APP-DIR /
   EXTRA-DIRS) and load ASDF SYSTEM-NAME. Returns REPO-ROOT."
  (let* ((dirs (append (when app-dir (list app-dir)) extra-dirs))
         (root (init-workspace :repo-root repo-root :extra-dirs dirs :release release)))
    (asdf:load-system system-name :verbose verbose :force force)
    root))
