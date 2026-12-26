;;;; examples_cl/ring_hello/build.lisp
;;;; Standalone SBCL executable builder (`dist/bin/ring_hello`) with `--smoke` & `serve`.

(in-package #:cl-user)

(defparameter *build-dir*
  (make-pathname :name nil :type nil :defaults (or *load-truename* *compile-file-truename*)))
(unless (find-package '#:examples-bootstrap)
  (load (merge-pathnames #P"../bootstrap.lisp" *build-dir*)))

(pushnew :mandrill-skip-smoke-autorun *features*)
(examples-bootstrap:load-app :ring-hello)
(load (merge-pathnames #P"smoke-test.lisp" *build-dir*))

(defun %ring-hello-entry ()
  (let* ((args (rest sb-ext:*posix-argv*))
         (cmd  (first args)))
    (mandrill-ffi:reopen-runtime-library)
    (cond
      ((or (null cmd) (string= cmd "--smoke") (string= cmd "smoke"))
       (funcall (find-symbol "RUN-RING-HELLO-SMOKE" '#:ring-hello-smoke))
       (sb-ext:exit :code 0))
      ((string= cmd "serve")
       (let ((bind-addr (or (second (member "--bind" args :test #'string=)) "127.0.0.1:8080")))
         (effect-ring:serve ring-hello:*ring-hello-app*
                            :budget (ring-hello:ring-hello-budget)
                            :routes ring-hello:*ring-hello-routes*
                            :bind-addr bind-addr
                            :banner-name "ring_hello"
                            :block t)
         (sb-ext:exit :code 0)))
      (t
       (format *error-output* "Usage: ring_hello [--smoke | serve --bind HOST:PORT]~%")
       (sb-ext:exit :code 2)))))

(let* ((repo-root examples-bootstrap:*workspace-root*)
       (bin-path  (merge-pathnames #P"dist/bin/ring_hello" repo-root)))
  (ensure-directories-exist bin-path)
  (mandrill-ffi:close-for-image-dump)
  (sb-ext:save-lisp-and-die bin-path
                            :toplevel #'%ring-hello-entry
                            :executable t
                            :compression nil))
