;;;; cl/effect_ring/testing.lisp
;;;;
;;;; Single unified zero-port synthetic Ring test adapter (`ring:with-test-server`,
;;;; `ring:request!`, `ring:get!`, `ring:post!`, `ring:put!`, `ring:patch!`,
;;;; `ring:delete!`, `ring:expect-http`, `ring:assert-*`) backed strictly by
;;;; Rust `server-inject-synthetic-request` + `http-request-snapshot` +
;;;; `server-read-synthetic-response-packed` with guaranteed 0-leak teardown.

(cl:in-package #:effect-ring-internal)

(defstruct (ring-test-client (:constructor %make-ring-test-client))
  (runtime-handle nil)
  (scheduler nil)
  (handler nil)
  (env nil)
  (route-id->name (make-hash-table :test 'eql))
  (request-transform-fn nil)
  (dispatch-commit-fn nil)
  (headers-cap 0 :type fixnum)
  (body-cap 0 :type fixnum))

(defstruct (ring-test-response (:constructor %make-ring-test-response))
  (status 0 :type fixnum)
  (headers "" :type string)
  (headers-alist nil :type list)
  (body "" :type string)
  (body-octets (effect-internal:make-empty-octets) :type (simple-array (unsigned-byte 8) (*))))

(defun effect-ring:resp-status (resp)       (ring-test-response-status resp))
(defun effect-ring:resp-headers (resp)      (ring-test-response-headers resp))
(defun effect-ring:resp-header-alist (resp) (ring-test-response-headers-alist resp))
(defun effect-ring:resp-body (resp)         (ring-test-response-body resp))
(defun effect-ring:resp-body-octets (resp)  (ring-test-response-body-octets resp))

(defun effect-ring:resp-header (resp name)
  "Lookup first response header matching NAME (case-insensitive string or keyword), or NIL."
  (let ((target (if (keywordp name) (string-downcase (symbol-name name)) (princ-to-string name))))
    (cdr (assoc target (ring-test-response-headers-alist resp) :test #'string-equal))))

(defun format-header-alist (alist)
  (with-output-to-string (out)
    (dolist (pair alist)
      (format out "~A: ~A~C~C" (car pair) (cdr pair) #\Return #\Newline))))

(defun %normalize-test-header-value (hk v)
  (cond
    ((null v) nil)
    ((stringp v) v)
    ((keywordp v)
     (if (or (string-equal hk "accept-language")
             (string-equal hk "content-language")
             (search "locale" (string-downcase hk)))
         (effect-server-web:canonicalize-bcp47-keyword v)
         (string-downcase (symbol-name v))))
    (t (princ-to-string v))))

(defun normalize-test-headers (headers)
  "Normalize either an alist `((name . val) ...)` OR a keyword plist `(:host \"...\" :accept-language :fr-FR)`."
  (cond
    ((null headers) nil)
    ((and (consp headers) (keywordp (first headers)))
     (unless (evenp (length headers))
       (error "ring:request!: keyword :headers plist must have even length, got ~S" headers))
     (loop for (k v) on headers by #'cddr
           for hk = (if (keywordp k) (string-downcase (symbol-name k)) (princ-to-string k))
           for hv = (%normalize-test-header-value hk v)
           when hv collect (cons hk hv)))
    ((listp headers)
     (loop for pair in headers
           for k = (car pair)
           for v = (if (consp (cdr pair)) (cadr pair) (cdr pair))
           for hk = (if (keywordp k) (string-downcase (symbol-name k)) (princ-to-string k))
           for hv = (%normalize-test-header-value hk v)
           when hv collect (cons hk hv)))
    (t (error "ring:request!: :headers must be an alist or keyword plist, got ~S" headers))))

(defun %resolve-ring-test-path (rt-raw path-or-route)
  "Resolve a raw path string OR typed route-keyword spec (`:home` or `(:greet :who \"Ada\")`)
   strictly via Rust `server-reverse-route-full`."
  (cond
    ((stringp path-or-route) path-or-route)
    ((keywordp path-or-route)
     (let ((rname (string-downcase (symbol-name path-or-route))))
       (multiple-value-bind (st url)
           (effect-server-internal:server-reverse-route-full rt-raw rname)
         (unless (= st effect-internal:+mandrill-status-ok+)
           (error "ring:request!: route reverse failed for ~S (status=~D)" path-or-route st))
         url)))
    ((and (consp path-or-route) (keywordp (first path-or-route)))
     (let ((rname (string-downcase (symbol-name (first path-or-route))))
           (plist (rest path-or-route)))
       (unless (evenp (length plist))
         (error "Typed route spec ~S requires even capture key/value plist" path-or-route))
       (let ((pairs (loop for (k v) on plist by #'cddr
                          collect (cons (substitute #\_ #\- (string-downcase (symbol-name k)))
                                        (cond
                                          ((stringp v)  v)
                                          ((keywordp v) (string-downcase (symbol-name v)))
                                          (t            (princ-to-string v)))))))
         (multiple-value-bind (st url)
             (effect-server-internal:server-reverse-route-full rt-raw rname :params pairs)
           (unless (= st effect-internal:+mandrill-status-ok+)
             (error "ring:request!: route reverse failed for ~S (status=~D)" path-or-route st))
           url))))
    (t (error "Expected path string or typed route spec (:route :k v ...), got ~S" path-or-route))))

(defun %call-with-test-server (handler body-fn &key budget routes web-config telemetry
                                                    (locale-default "en-US")
                                                    (workers 2) (batch-size 16) (poll-timeout-ms 25)
                                                    headers-cap body-cap
                                                    env-fn bootstrap-fn
                                                    request-transform-fn dispatch-commit-fn
                                                    on-stop)
  (unless budget
    (error "ring:with-test-server requires explicit verified :budget (zero magic budgets)"))
  (let* ((srv-slice  (effect-budget:budget-server-cap-bytes budget))
         (eff-hdr-cap (or headers-cap srv-slice))
         (eff-body-cap (or body-cap srv-slice))
         (rt-handle  (unwrap-coalton-result
                      (coalton:call-coalton-function effect:runtime-create budget)
                      "ring:with-test-server: runtime-create"))
         (rt-raw     (coalton:call-coalton-function effect:runtime-handle-raw rt-handle))
         (cancel-tok (new-coalton-cancel-token))
         (route-id->name (make-hash-table :test 'eql))
         (sched nil))
    (unwind-protect
         (progn
           (when routes
             (register-ring-routes! rt-raw routes route-id->name))
           (when web-config
             (bootstrap-ring-web-runtime! rt-raw web-config))
           (when telemetry
             (bootstrap-ring-telemetry-runtime! rt-raw telemetry))
           (when bootstrap-fn
             (funcall bootstrap-fn rt-handle rt-raw cancel-tok route-id->name))
           (setf sched (effect-internal:make-scheduler rt-raw workers batch-size poll-timeout-ms))
           (when telemetry
             (let ((otlp-fn (getf telemetry :otlp-handler)))
               (when otlp-fn
                 (effect-internal:scheduler-register-otlp-handler
                  sched
                  (effect-otel-internal:make-cl-otlp-event-handler rt-raw otlp-fn)))))
           (effect-internal:scheduler-start sched)
           (let* ((resolved-h (resolve-coalton-fn handler))
                  (live-env (if env-fn
                                (funcall env-fn rt-handle rt-raw sched cancel-tok)
                                (coalton:call-coalton-function
                                 effect-ring:%make-ring-env rt-handle cancel-tok locale-default)))
                  (client (%make-ring-test-client
                           :runtime-handle rt-handle
                           :scheduler sched
                           :handler resolved-h
                           :env live-env
                           :route-id->name route-id->name
                           :request-transform-fn request-transform-fn
                           :dispatch-commit-fn dispatch-commit-fn
                           :headers-cap eff-hdr-cap
                           :body-cap eff-body-cap)))
             (funcall body-fn client)))
      (when sched (ignore-errors (effect-internal:scheduler-stop sched nil)))
      (when on-stop (ignore-errors (funcall on-stop)))
      (let ((report (unwrap-coalton-result
                     (coalton:call-coalton-function effect:runtime-destroy rt-handle)
                     "ring:with-test-server: runtime-destroy")))
        (unless (coalton:call-coalton-function effect:shutdown-report-clean? report)
          (error "ring:with-test-server: teardown leak detected (status=~D leaked=~D unsettled=~D)"
                 (coalton:call-coalton-function effect:shutdown-report-status report)
                 (coalton:call-coalton-function effect:shutdown-report-leaked-bytes report)
                 (coalton:call-coalton-function effect:shutdown-report-unsettled-handles report)))))))

(defmacro effect-ring:with-test-server ((client-var handler &rest opts) &body body)
  "Run BODY against a zero-port synthetic Ring server over Rust `EventRing` + `FiberScheduler`
   with guaranteed 0-leak `MandrillShutdownReport` audit on exit."
  `(%call-with-test-server ,handler (lambda (,client-var) ,@body) ,@opts))

(defgeneric effect-ring:test-run-effect (client coalton-effect)
  (:documentation "Run a Coalton `Effect` on `client`'s cooperative fiber scheduler."))

(defmethod effect-ring:test-run-effect ((client ring-test-client) coalton-effect)
  (let ((exit-val (effect-internal:scheduler-run-effect
                   (ring-test-client-scheduler client)
                   coalton-effect
                   (ring-test-client-env client))))
    (multiple-value-bind (tag payload) (effect-internal:inspect-exit exit-val)
      (if (eq tag :succeeded) payload (error "ring:test-run-effect failed (~A): ~S" tag payload)))))

(defgeneric effect-ring:test-recent-logs (client)
  (:documentation "Read recent OTel/tracing log records from `client`'s runtime."))

(defmethod effect-ring:test-recent-logs ((client ring-test-client))
  (effect-ring:test-run-effect client (coalton:call-coalton-function effect-ring::%ring-recent-logs)))

(defgeneric effect-ring:test-inflight-ops (client)
  (:documentation "Snapshot active Rust `EventRing` in-flight ops TSV from `client`'s runtime."))

(defmethod effect-ring:test-inflight-ops ((client ring-test-client))
  (effect-ring:test-run-effect client (coalton:call-coalton-function effect-ring::%ring-inflight-ops)))

(defgeneric effect-ring:test-inflight-fibers (client)
  (:documentation "Snapshot active CL cooperative fiber tasks (`eff:inflight-fibers`) on `client`'s scheduler."))

(defmethod effect-ring:test-inflight-fibers ((client ring-test-client))
  (effect-ring:test-run-effect client (coalton:call-coalton-function effect-ring::%ring-inflight-fibers)))

(defun effect-ring:request! (client method path-or-route &key (query "") headers (body "")
                                                              request-transform-fn)
  "Inject a zero-port synthetic HTTP request through Rust Layer-1 `Pipeline` and `client`'s
   Ring handler, returning a `ring-test-response`."
  (let* ((rt-raw (coalton:call-coalton-function effect:runtime-handle-raw
                                                (ring-test-client-runtime-handle client)))
         (started-at (get-internal-real-time))
         (path (%resolve-ring-test-path rt-raw path-or-route))
         (norm-headers (normalize-test-headers headers))
         (method-str (string-upcase (if (symbolp method) (symbol-name method) method)))
         (body-octets (if (stringp body) (effect-internal:string->octets body) body))
         (xform (or request-transform-fn (ring-test-client-request-transform-fn client)))
         (commit-fn (or (ring-test-client-dispatch-commit-fn client)
                        (lambda (req-id ring-req)
                          (coalton:call-coalton-function
                           effect-ring::%dispatch-and-commit-ring-env
                           (ring-test-client-handler client) req-id ring-req)))))
    (multiple-value-bind (inj-st req-id)
        (effect-server-internal:server-inject-synthetic-request
         rt-raw method-str path :query query :headers norm-headers :body body-octets)
      (unless (= inj-st effect-internal:+mandrill-status-ok+)
        (error "ring:request! (~A ~A): inject failed (status=~D)" method-str path inj-st))
      ;; Handle Layer-1 short-circuits (e.g. 304 / 413) where request is already settled
      (let ((route-label path))
        (multiple-value-bind (snap-st snap)
            (effect-server-internal:http-request-snapshot rt-raw req-id)
          (when (= snap-st effect-internal:+mandrill-status-ok+)
            (let* ((base-req (snapshot->ring-request req-id snap
                                                     :route-id->name (ring-test-client-route-id->name client)))
                   (ring-req (if xform (funcall xform base-req) base-req)))
              (setf route-label (%normalized-route-label base-req))
              (effect-ring:test-run-effect client (funcall commit-fn req-id ring-req))))
          (multiple-value-bind (rst status hdrs-alist body-bytes)
              (effect-server-internal:server-read-synthetic-response-packed
               rt-raw req-id
               :headers-capacity (ring-test-client-headers-cap client)
               :body-capacity (ring-test-client-body-cap client))
            (unless (= rst effect-internal:+mandrill-status-ok+)
              (error "ring:request! (~A ~A): read-synthetic-response-packed failed (status=~D)"
                     method-str path rst))
            (%emit-ring-access-log rt-raw nil method-str route-label status started-at)
            (let* ((octs (or body-bytes (effect-internal:make-empty-octets)))
                   (dec  (effect-internal:octets->string-checked octs))
                   (body-str (if (car dec) (cdr dec) "")))
              (%make-ring-test-response
               :status status
               :headers (format-header-alist hdrs-alist)
               :headers-alist hdrs-alist
               :body body-str
               :body-octets octs))))))))

(defun effect-ring:get! (client path-or-route &key (query "") headers request-transform-fn)
  (effect-ring:request! client :get path-or-route :query query :headers headers
                        :request-transform-fn request-transform-fn))

(defun effect-ring:post! (client path-or-route &key (query "") headers (body "") request-transform-fn)
  (effect-ring:request! client :post path-or-route :query query :headers headers :body body
                        :request-transform-fn request-transform-fn))

(defun effect-ring:put! (client path-or-route &key (query "") headers (body "") request-transform-fn)
  (effect-ring:request! client :put path-or-route :query query :headers headers :body body
                        :request-transform-fn request-transform-fn))

(defun effect-ring:patch! (client path-or-route &key (query "") headers (body "") request-transform-fn)
  (effect-ring:request! client :patch path-or-route :query query :headers headers :body body
                        :request-transform-fn request-transform-fn))

(defun effect-ring:delete! (client path-or-route &key (query "") headers (body "") request-transform-fn)
  (effect-ring:request! client :delete path-or-route :query query :headers headers :body body
                        :request-transform-fn request-transform-fn))

(defun effect-ring:assert-status (resp expected)
  (unless (= (effect-ring:resp-status resp) expected)
    (error "Expected HTTP status ~D, got ~D (body: ~S)"
           expected (effect-ring:resp-status resp) (effect-ring:resp-body resp)))
  t)

(defun effect-ring:assert-header (resp name expected-substr)
  (let ((target (if (keywordp name) (string-downcase (symbol-name name)) (princ-to-string name)))
        (alist  (ring-test-response-headers-alist resp)))
    (unless (some (lambda (pair)
                    (and (string-equal (car pair) target)
                         (search expected-substr (cdr pair))))
                  alist)
      (error "Expected header ~A containing ~S, got headers:~%~A"
             name expected-substr (effect-ring:resp-headers resp))))
  t)

(defun effect-ring:assert-body (resp expected-substr)
  (unless (search expected-substr (effect-ring:resp-body resp))
    (error "Expected response body containing ~S, got:~%~A"
           expected-substr (effect-ring:resp-body resp)))
  t)

(defun effect-ring:expect-http (resp &key status headers body not-body)
  "Assert HTTP status, header substrings, and body/not-body substrings in one call; returns RESP."
  (when status (effect-ring:assert-status resp status))
  (when headers
    (cond
      ((and (consp headers) (keywordp (first headers)))
       (loop for (k v) on headers by #'cddr
             do (effect-ring:assert-header resp k v)))
      ((listp headers)
       (dolist (pair headers)
         (effect-ring:assert-header resp (car pair) (if (consp (cdr pair)) (cadr pair) (cdr pair)))))))
  (when body
    (dolist (needle (if (listp body) body (list body)))
      (effect-ring:assert-body resp needle)))
  (when not-body
    (let ((b (effect-ring:resp-body resp)))
      (dolist (needle (if (listp not-body) not-body (list not-body)))
        (when (search needle b)
          (error "Expected response body NOT to contain ~S, got:~%~A" needle b)))))
  resp)
