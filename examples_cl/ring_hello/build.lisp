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
       (let* ((bind-addr (or (second (member "--bind" args :test #'string=)) "127.0.0.1:8080"))
              (telemetry (copy-list (ring-hello:ring-hello-telemetry)))
              (log-filter (or (second (member "--log-filter" args :test #'string=))
                              (let ((v (sb-ext:posix-getenv "MER_LOG_FILTER")))
                                (and v (plusp (length v)) v))
                              (let ((v (sb-ext:posix-getenv "RUST_LOG")))
                                (and v (plusp (length v)) v))))
              (log-format (second (member "--log-format" args :test #'string=)))
              (exporter   (second (member "--otel-exporter" args :test #'string=)))
              (endpoint   (or (second (member "--otel-endpoint" args :test #'string=))
                              (let ((v (sb-ext:posix-getenv "OTEL_EXPORTER_OTLP_ENDPOINT")))
                                (and v (plusp (length v)) v))))
              (svc-name   (or (second (member "--otel-service-name" args :test #'string=))
                              (let ((v (sb-ext:posix-getenv "OTEL_SERVICE_NAME")))
                                (and v (plusp (length v)) v))))
              (log-routing (second (member "--otel-log-routing" args :test #'string=)))
              (shutdown-ms (second (member "--otel-shutdown-budget-ms" args :test #'string=))))
         (when log-filter
           (setf (getf telemetry :log-filter) log-filter))
         (when (member "--console-logs" args :test #'string=)
           (setf (getf telemetry :console-output) t))
         (when (member "--no-console-logs" args :test #'string=)
           (setf (getf telemetry :console-output) nil))
         (when (member "--trace-event-ring" args :test #'string=)
           (setf (getf telemetry :trace-event-ring) t))
         (when (member "--no-trace-event-ring" args :test #'string=)
           (setf (getf telemetry :trace-event-ring) nil))
         (when log-format
           (setf (getf telemetry :json-format) (string-equal log-format "json")))
         (when exporter
           (setf (getf telemetry :exporter) (intern (string-upcase exporter) :keyword)))
         (when endpoint
           (setf (getf telemetry :otlp-endpoint) endpoint))
         (when svc-name
           (setf (getf telemetry :service-name) svc-name))
         (when log-routing
           (setf (getf telemetry :log-routing) (intern (string-upcase log-routing) :keyword)))
         (when shutdown-ms
           (setf (getf telemetry :shutdown-budget-ms) (parse-integer shutdown-ms)))
         (effect-ring:serve ring-hello:*ring-hello-app*
                            :budget (ring-hello:ring-hello-budget)
                            :telemetry telemetry
                            :routes ring-hello:*ring-hello-routes*
                            :bind-addr bind-addr
                            :banner-name "ring_hello"
                            :block t)
         (sb-ext:exit :code 0)))
      (t
       (format *error-output*
               "Usage: ring_hello [--smoke | serve --bind HOST:PORT [--log-filter EXPR] [--console-logs|--no-console-logs] [--log-format text|json] [--otel-exporter ring-only|console|json|otlp] [--otel-endpoint URL] [--otel-service-name NAME] [--otel-log-routing MODE] [--otel-shutdown-budget-ms MS] [--trace-event-ring|--no-trace-event-ring]]~%")
       (sb-ext:exit :code 2)))))

(let* ((repo-root examples-bootstrap:*workspace-root*)
       (bin-path  (merge-pathnames #P"dist/bin/ring_hello" repo-root)))
  (ensure-directories-exist bin-path)
  (mandrill-ffi:close-for-image-dump)
  (sb-ext:save-lisp-and-die bin-path
                            :toplevel #'%ring-hello-entry
                            :executable t
                            :compression nil))
