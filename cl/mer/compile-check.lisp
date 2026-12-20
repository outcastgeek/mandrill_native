;;;; cl/mer/compile-check.lisp
;;;;
;;;; Isolated `sbcl --non-interactive --no-userinit` subprocess negative
;;;; compile-fail verifier (`mer-internal:run-sbcl-compile-check`).

(cl:in-package #:mer-internal)

  (defun %find-cl-workspace-dir (override-dir)
    (or override-dir
        (ignore-errors
          (truename (merge-pathnames #P"../" (asdf:system-source-directory :mer))))
        (ignore-errors (truename (merge-pathnames #P"cl/" *default-pathname-defaults*)))
        *default-pathname-defaults*))

  (defun run-sbcl-compile-check (snippet-code &key (expected-substring "") (workspace-dir nil))
    "Compile SNIPPET-CODE in an isolated `sbcl --non-interactive --no-userinit` subprocess.
Returns `(values passed-p exit-code combined-output)`."
    (let* ((ws-namestring (namestring (%find-cl-workspace-dir workspace-dir)))
           (stamp (get-universal-time))
           (nonce (random 1000000))
           (tmp-lisp (format nil "/tmp/mer-neg-proof-~D-~D.lisp" stamp nonce))
           (tmp-fasl (format nil "/tmp/mer-neg-proof-~D-~D.fasl" stamp nonce))
           (ql-setup (namestring (merge-pathnames #P"quicklisp/setup.lisp" (user-homedir-pathname))))
           (driver
             (format nil
                     "(progn ~
                        (when (probe-file ~S) (load ~S)) ~
                        (asdf:initialize-source-registry ~
                          `(:source-registry (:tree ,(pathname ~S)) :inherit-configuration)) ~
                        (handler-case ~
                            (progn ~
                              (asdf:load-system \"mer\" :verbose nil) ~
                              (multiple-value-bind (fasl warnings-p failure-p) ~
                                  (compile-file ~S :output-file ~S :verbose nil :print nil) ~
                                (declare (ignore fasl warnings-p)) ~
                                (if failure-p (sb-ext:exit :code 2) (sb-ext:exit :code 0)))) ~
                          (error (c) ~
                            (format *error-output* \"~~%COMPILE-FAIL-CONDITION: ~~A~~%\" c) ~
                            (finish-output *error-output*) ~
                            (sb-ext:exit :code 1))))"
                     ql-setup ql-setup ws-namestring tmp-lisp tmp-fasl)))
      (unwind-protect
           (progn
             (with-open-file (out tmp-lisp :direction :output :if-exists :supersede
                                           :if-does-not-exist :create :external-format :utf-8)
               (write-string snippet-code out)
               (terpri out))
             (multiple-value-bind (stdout stderr exit-code)
                 (uiop:run-program
                  (list "sbcl" "--non-interactive" "--no-userinit"
                        "--eval" "(require :asdf)"
                        "--eval" driver)
                  :output :string :error-output :string :ignore-error-status t)
               (let* ((combined (concatenate 'string (or stdout "") (or stderr "")))
                      (nonzero (not (zerop exit-code)))
                      (diag-match (or (zerop (length expected-substring))
                                      (not (null (search expected-substring combined))))))
                 (values (and nonzero diag-match) exit-code combined))))
        (when (probe-file tmp-lisp) (ignore-errors (delete-file tmp-lisp)))
        (when (probe-file tmp-fasl) (ignore-errors (delete-file tmp-fasl))))))
