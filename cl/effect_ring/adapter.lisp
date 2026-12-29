;;;; cl/effect_ring/adapter.lisp
;;;;
;;;; Single unified live `EventRing` + `FiberScheduler` HTTP/1.1 + Streaming +
;;;; HTML5 DSD Suspense + SSE + Ring SPEC §3 WebSocket server adapter:
;;;; - `commit-ring-response` (polymorphic Coalton committer for EVERY `RingBody :r`)
;;;; - `ring:serve`, `ring:with-server`, `ring:close!`, `ring:server-port`
;;;; - Handles `HttpRequest`, `WsConnect`, `WsMessageText`, `WsMessageBytes`,
;;;;   `WsPing`, `WsPong`, `WsDisconnect`, and `HttpClientDisconnect` cooperative cancellation
;;;; - Enforces strict 0-leak `MandrillShutdownReport` audit on teardown.

(cl:in-package #:effect-ring)

(coalton-toplevel

  ;; 1. Single Universal `RingResponse` Committer Across ALL `RingBody` Modes -

  (declare %append-cookie-headers ((List srv:HeaderPair) * (List String) -> (List srv:HeaderPair)))
  (define (%append-cookie-headers hdrs cookies)
    (match cookies
      ((Nil) hdrs)
      (_ (append hdrs (map (fn (c) (srv:make-header-pair "set-cookie" c)) cookies)))))

  (declare %split-content-type ((List srv:HeaderPair) -> (Tuple String (List srv:HeaderPair))))
  (define (%split-content-type hdrs)
    (let ((ct (eff:opt-or "" (%find-header-exact "content-type" hdrs)))
          (rest (%headers-remove-ci "content-type" hdrs)))
      (Tuple ct rest)))

  (declare %merge-file-headers ((List srv:HeaderPair) * (List srv:HeaderPair) -> (List srv:HeaderPair)))
  (define (%merge-file-headers base-hdrs extra-hdrs)
    (match extra-hdrs
      ((Nil) base-hdrs)
      ((Cons h rest)
       (%merge-file-headers
        (if (== (str:downcase (srv:header-pair-name h)) "set-cookie")
            (append base-hdrs (singleton h))
            (%upsert-response-header (str:downcase (srv:header-pair-name h))
                                     (srv:header-pair-value h)
                                     base-hdrs))
        rest))))

  (declare %map-html-to-server-err (html:HtmlError -> srv:ServerError))
  (define (%map-html-to-server-err err)
    (srv:server-error-from-status (html:html-error->status err) (html:html-error-message err)))

  (declare %map-rt-to-server-err (eff:RuntimeError -> srv:ServerError))
  (define (%map-rt-to-server-err err)
    (srv:server-error-from-status (eff:runtime-error->status err) (eff:runtime-error-message err)))

  (declare %map-ring-to-server-err (RingError -> srv:ServerError))
  (define (%map-ring-to-server-err err)
    (srv:ServerInternalDefect (ring-error-message err)))

  (declare commit-ring-response
           ((eff:HasRuntime :r) (eff:HasHtml :r)
            => U64 * (RingResponse :r)
            -> (eff:Effect :r srv:ServerError (Optional (Tuple (WsListener :r) (Optional String))))))
  (define (commit-ring-response req-id resp)
    "Commit `resp` onto active Rust HTTP/WebSocket request handle `req-id`.
     Returns `(Some (Tuple listener subprotocol))` when upgrading a WebSocket connection."
    (let* ((status-code (response-status resp))
           (all-hdrs    (%append-cookie-headers (response-headers resp) (response-cookies resp))))
      (match (response-body resp)
        ((BodyAlreadyStreamed)
         (eff:eff-succeed None))
        ((BodyEmpty)
         (match (%split-content-type all-hdrs)
           ((Tuple ct rest-hdrs)
            (eff:eff-map (fn (_) None)
                         (srv:respond-bytes req-id
                                            (srv:response-head status-code ct rest-hdrs srv:+response-flag-none+)
                                            (eff:octets-empty))))))
        ((BodyText text)
         (match (%split-content-type all-hdrs)
           ((Tuple ct rest-hdrs)
            (let ((eff-ct (if (eff:str-empty? ct) "text/plain; charset=utf-8" ct)))
              (eff:eff-map (fn (_) None)
                           (srv:respond-bytes req-id
                                              (srv:response-head status-code eff-ct rest-hdrs srv:+response-flag-none+)
                                              (eff:octets-from-string text)))))))
        ((BodyBytes octs)
         (match (%split-content-type all-hdrs)
           ((Tuple ct rest-hdrs)
            (let ((eff-ct (if (eff:str-empty? ct) "application/octet-stream" ct)))
              (eff:eff-map (fn (_) None)
                           (srv:respond-bytes req-id
                                              (srv:response-head status-code eff-ct rest-hdrs srv:+response-flag-none+)
                                              octs))))))
        ((BodyHtml render-fn)
         (match (%split-content-type all-hdrs)
           ((Tuple ct rest-hdrs)
            (let ((eff-ct (if (eff:str-empty? ct) "text/html; charset=utf-8" ct)))
              (do
                (rendered <- (eff:eff-map-error %map-html-to-server-err
                                                (html:render-html-to-string render-fn)))
                (_ <- (srv:respond-bytes req-id
                                         (srv:response-head status-code eff-ct rest-hdrs srv:+response-flag-none+)
                                         (eff:octets-from-string rendered)))
                (eff:eff-succeed None))))))
        ((BodyJson write-fn)
         (match (%split-content-type all-hdrs)
           ((Tuple ct rest-hdrs)
            (let ((eff-ct (if (eff:str-empty? ct) "application/json; charset=utf-8" ct)))
              (do
                (encoded <- (eff:eff-map-error %map-rt-to-server-err
                                               (eff:json-with-writer 0 write-fn)))
                (_ <- (srv:respond-bytes req-id
                                         (srv:response-head status-code eff-ct rest-hdrs srv:+response-flag-none+)
                                         (eff:octets-from-string encoded)))
                (eff:eff-succeed None))))))
        ((BodyFile file-resp)
         (let* ((f-status (web:static-file-status file-resp))
                (f-ct     (web:static-file-content-type file-resp))
                (merged   (%merge-file-headers (web:static-file-headers file-resp) all-hdrs))
                (rest-hdrs (%headers-remove-ci "content-type" merged)))
           (eff:eff-map (fn (_) None)
                        (srv:respond-bytes req-id
                                           (srv:response-head f-status f-ct rest-hdrs srv:+response-flag-none+)
                                           (web:static-file-body file-resp)))))
        ((BodyStream stream-fn)
         (match (%split-content-type all-hdrs)
           ((Tuple ct rest-hdrs)
            (eff:eff-map (fn (_) None)
                         (srv:with-response-stream
                          req-id
                          (srv:response-head status-code ct rest-hdrs srv:+response-flag-stream+)
                          stream-fn)))))
        ((BodySuspense doc)
         (eff:eff-map (fn (_) None)
                      (eff:eff-map-error %map-html-to-server-err
                                         (html:stream-http-suspense req-id doc))))
        ((BodySse spec)
         (match (%split-content-type all-hdrs)
           ((Tuple ct rest-hdrs)
            (let ((eff-ct (if (eff:str-empty? ct) "text/event-stream; charset=utf-8" ct))
                  (flags  (lisp (-> U16) ()
                            (cl:logior srv-int:+mandrill-response-flag-stream+
                                       srv-int:+mandrill-response-flag-sse+))))
              (eff:eff-map (fn (_) None)
                           (srv:with-response-stream
                            req-id
                            (srv:response-head status-code eff-ct rest-hdrs flags)
                            (fn (push-fn)
                              (eff:eff-map-error %map-ring-to-server-err
                                                 ((sse-spec-run spec) (%make-sse-writer push-fn))))))))))
        ((BodyWebSocket ws-spec)
         (let* ((listener  (ws-upgrade-listener ws-spec))
                (proto-opt (ws-upgrade-protocol ws-spec))
                (ws-hdrs   (match proto-opt
                             ((Some p) (%upsert-response-header "sec-websocket-protocol" p all-hdrs))
                             ((None)   all-hdrs)))
                (flags     (match (ws-listener-on-ping listener)
                             ((Some _) srv:+response-flag-ws-custom-ping+)
                             ((None)   srv:+response-flag-none+))))
           (do
             (_ <- (srv:respond-bytes req-id
                                      (srv:response-head 101 "" ws-hdrs flags)
                                      (eff:octets-empty)))
             (eff:eff-succeed (Some (Tuple listener proto-opt)))))))))

  ;; Monomorphic `RingEnv` Dispatch + Commit + WebSocket Trampolines for CL ---

  (declare %response-committed-status ((RingResponse :r) -> U16))
  (define (%response-committed-status resp)
    (match (response-body resp)
      ((BodyFile file-resp) (web:static-file-status file-resp))
      ((BodyWebSocket _)    101)
      (_                    (response-status resp))))

  (declare %dispatch-and-commit-ring-env-status
           ((RingRequest -> (eff:Effect RingEnv RingError (RingResponse RingEnv))) * U64 * RingRequest
            -> (eff:Effect RingEnv srv:ServerError
                           (Tuple U16 (Optional (Tuple (WsListener RingEnv) (Optional String)))))))
  (define (%dispatch-and-commit-ring-env-status handler req-id req)
    (do
      (resp <- (eff:eff-catch-all (handler req)
                                  (fn (err) (eff:eff-succeed (ring-error->response err)))))
      (let status-code = (%response-committed-status resp))
      (ws-opt <- (commit-ring-response req-id resp))
      (eff:eff-succeed (Tuple status-code ws-opt))))

  (declare %dispatch-and-commit-ring-env
           ((RingRequest -> (eff:Effect RingEnv RingError (RingResponse RingEnv))) * U64 * RingRequest
            -> (eff:Effect RingEnv srv:ServerError (Optional (Tuple (WsListener RingEnv) (Optional String))))))
  (define (%dispatch-and-commit-ring-env handler req-id req)
    (do
      (resp <- (eff:eff-catch-all (handler req)
                                  (fn (err) (eff:eff-succeed (ring-error->response err)))))
      (commit-ring-response req-id resp)))

  (declare %commit-ring-response-ring-env
           (U64 * (RingResponse RingEnv)
            -> (eff:Effect RingEnv srv:ServerError (Optional (Tuple (WsListener RingEnv) (Optional String))))))
  (define (%commit-ring-response-ring-env req-id resp)
    (commit-ring-response req-id resp))

  (declare %new-ws-socket-effect (U64 * (Optional String) -> (eff:Effect :r :e WsSocket)))
  (define (%new-ws-socket-effect conn-id subproto)
    (eff:eff-map (fn (open-ref) (%make-ws-socket conn-id open-ref subproto))
                 (eff:ref-make True)))

  (declare %make-ws-socket-sync (U64 * (Optional String) -> WsSocket))
  (define (%make-ws-socket-sync conn-id subproto)
    (match (eff:run-effect-sync (the (eff:Effect Unit Unit WsSocket) (%new-ws-socket-effect conn-id subproto)) Unit)
      ((eff:Succeeded sock) sock)
      (_ (lisp (-> WsSocket) () (cl:error "Failed to allocate WsSocket open-ref")))))

  (declare %ws-run-on-open ((WsListener :r) * WsSocket -> (Optional (eff:Effect :r RingError Unit))))
  (define (%ws-run-on-open listener sock)
    (match (ws-listener-on-open listener)
      ((Some f) (Some (f sock)))
      ((None)   None)))

  (declare %ws-run-on-message ((WsListener :r) * WsSocket * String -> (Optional (eff:Effect :r RingError Unit))))
  (define (%ws-run-on-message listener sock text)
    (match (ws-listener-on-message listener)
      ((Some f) (Some (f sock text)))
      ((None)   None)))

  (declare %ws-run-on-bytes ((WsListener :r) * WsSocket * eff:Octets -> (Optional (eff:Effect :r RingError Unit))))
  (define (%ws-run-on-bytes listener sock octs)
    (match (ws-listener-on-bytes listener)
      ((Some f) (Some (f sock octs)))
      ((None)   None)))

  (declare %ws-run-on-ping ((WsListener :r) * WsSocket * eff:Octets -> (Optional (eff:Effect :r RingError Unit))))
  (define (%ws-run-on-ping listener sock octs)
    (match (ws-listener-on-ping listener)
      ((Some f) (Some (f sock octs)))
      ((None)   None)))

  (declare %ws-run-on-pong ((WsListener :r) * WsSocket * eff:Octets -> (Optional (eff:Effect :r RingError Unit))))
  (define (%ws-run-on-pong listener sock octs)
    (match (ws-listener-on-pong listener)
      ((Some f) (Some (f sock octs)))
      ((None)   None)))

  (declare %ws-run-on-error ((WsListener :r) * WsSocket * RingError -> (Optional (eff:Effect :r RingError Unit))))
  (define (%ws-run-on-error listener sock err)
    (match (ws-listener-on-error listener)
      ((Some f) (Some (f sock err)))
      ((None)   None)))

  (declare %ws-run-on-close ((WsListener :r) * WsSocket * U16 * String -> (Optional (eff:Effect :r RingError Unit))))
  (define (%ws-run-on-close listener sock code reason)
    (match (ws-listener-on-close listener)
      ((Some f) (Some (do (_ <- (%ws-mark-closed! sock)) (f sock code reason))))
      ((None)   (Some (%ws-mark-closed! sock))))))

;;; 2. Host CL `EventRing` + `FiberScheduler` Live Server (`#:effect-ring-internal`)

(cl:in-package #:effect-ring-internal)

(defun resolve-coalton-fn (designator)
  "Resolve a Coalton function symbol or function object."
  (cond
    ((symbolp designator)
     (if (boundp designator) (symbol-value designator) (symbol-function designator)))
    (t designator)))

(defun unwrap-coalton-result (res context-label)
  (let ((ok-p (coalton:coalton
               (coalton:match (coalton:lisp (coalton:-> (coalton-prelude:Result effect:RawVal effect:RawVal)) () res)
                 ((coalton-prelude:Ok coalton:_) coalton:True)
                 ((coalton-prelude:Err coalton:_) coalton:False)))))
    (if ok-p
        (coalton:coalton
         (coalton:match (coalton:lisp (coalton:-> (coalton-prelude:Result effect:RawVal effect:RawVal)) () res)
           ((coalton-prelude:Ok v) v)
           ((coalton-prelude:Err coalton:_) (coalton:lisp (coalton:-> effect:RawVal) () nil))))
        (let ((err (coalton:coalton
                    (coalton:match (coalton:lisp (coalton:-> (coalton-prelude:Result effect:RawVal effect:RawVal)) () res)
                      ((coalton-prelude:Ok coalton:_) (coalton:lisp (coalton:-> effect:RawVal) () nil))
                      ((coalton-prelude:Err e) e)))))
          (error "~A failed: ~S" context-label err)))))

(defun %unwrap-coalton-opt (opt)
  "Return `(values present-p value)` from a Coalton `(Optional a)`."
  (let ((present (coalton:coalton
                  (coalton:match (coalton:lisp (coalton:-> (coalton-prelude:Optional effect:RawVal)) () opt)
                    ((coalton-prelude:Some coalton:_) coalton:True)
                    ((coalton-prelude:None) coalton:False)))))
    (if present
        (values t
                (coalton:coalton
                 (coalton:match (coalton:lisp (coalton:-> (coalton-prelude:Optional effect:RawVal)) () opt)
                   ((coalton-prelude:Some v) v)
                   ((coalton-prelude:None) (coalton:lisp (coalton:-> effect:RawVal) () nil)))))
        (values nil nil))))

(defun new-coalton-cancel-token ()
  (multiple-value-bind (tag tok)
      (effect-internal:inspect-exit
       (coalton:call-coalton-function
        effect:run-effect-sync
        (coalton:call-coalton-function effect:cancellation-new)
        effect-internal:*coalton-unit*))
    (if (eq tag :succeeded) tok (error "effect-ring: failed to allocate cancellation token"))))

(defun %cl-list->coalton-headers (alist)
  (let ((acc (coalton:coalton coalton:Nil)))
    (dolist (p (reverse alist) acc)
      (setf acc (coalton:call-coalton-function
                 coalton:Cons
                 (coalton:call-coalton-function effect-server:make-header-pair (car p) (cdr p))
                 acc)))))

(defun %cl-list->coalton-pairs (alist)
  (let ((acc (coalton:coalton coalton:Nil)))
    (dolist (p (reverse alist) acc)
      (setf acc (coalton:call-coalton-function
                 coalton:Cons
                 (coalton:call-coalton-function coalton-prelude:Tuple (car p) (cdr p))
                 acc)))))

(defun snapshot->ring-request (req-id snap &key route-id->name)
  "Convert a Rust `http-request-snapshot-info` into an immutable Ring SPEC §1.4 `RingRequest`."
  (let* ((route-id    (effect-server-internal:http-request-snapshot-info-route-id snap))
         (method-str  (effect-server-internal:http-request-snapshot-info-method snap))
         (method-val  (coalton:call-coalton-function effect-server:server-method-from-string method-str))
         (uri         (effect-server-internal:http-request-snapshot-info-path snap))
         (raw-query   (effect-server-internal:http-request-snapshot-info-query snap))
         (query-opt   (if (and (stringp raw-query) (plusp (length raw-query)))
                          (coalton:call-coalton-function coalton-prelude:Some raw-query)
                          (coalton:coalton coalton-prelude:None)))
         (is-ws       (not (null (effect-server-internal:http-request-snapshot-info-is-websocket snap))))
         (secure-p    (not (null (effect-server-internal:http-request-snapshot-info-secure-transport snap))))
         (scheme-val  (cond
                        ((and is-ws secure-p) (coalton:coalton effect-ring:SchemeWss))
                        (is-ws                (coalton:coalton effect-ring:SchemeWs))
                        (secure-p             (coalton:coalton effect-ring:SchemeHttps))
                        (t                    (coalton:coalton effect-ring:SchemeHttp))))
         (server-port (effect-server-internal:http-request-snapshot-info-server-port snap))
         (remote-addr (effect-server-internal:http-request-snapshot-info-remote-addr snap))
         (protocol    (effect-server-internal:http-request-snapshot-info-protocol snap))
         (csp-nonce   (effect-server-internal:http-request-snapshot-info-csp-nonce snap))
         (locale-raw  (effect-server-internal:http-request-snapshot-info-locale-tag snap))
         (locale      (if (plusp (length locale-raw)) locale-raw "en-US"))
         (trace-hi    (effect-server-internal:http-request-snapshot-info-trace-id-hi snap))
         (trace-lo    (effect-server-internal:http-request-snapshot-info-trace-id-lo snap))
         (headers     (%cl-list->coalton-headers
                       (effect-server-internal:http-request-snapshot-info-headers snap)))
         (caps        (%cl-list->coalton-pairs
                       (effect-server-internal:http-request-snapshot-info-captures snap)))
         (path-params (coalton:call-coalton-function effect:params-from-pairs caps))
         (body        (or (effect-server-internal:http-request-snapshot-info-body snap)
                          (effect-internal:make-empty-octets)))
         (req         (coalton:call-coalton-function
                       effect-ring:%make-ring-request
                       server-port "" remote-addr uri query-opt scheme-val method-val
                       protocol headers body req-id route-id
                       (if is-ws (coalton:coalton coalton:True) (coalton:coalton coalton:False))
                       csp-nonce locale trace-hi trace-lo path-params)))
    (let ((rname (and route-id->name (gethash route-id route-id->name))))
      (if (and rname (plusp (length rname)))
          (coalton:call-coalton-function
           effect-ring:req-ext-assoc
           (coalton:coalton effect-ring:+key-route-name+)
           rname
           req)
          req))))

(defun register-ring-routes! (rt-raw route-table route-id->name)
  "Register a Coalton `RingRouteTable`'s entries into Rust `effect_server` and populate ROUTE-ID->NAME."
  (when route-table
    (let ((entries (coalton:call-coalton-function effect-ring:ring-route-table-entries route-table)))
      (loop while (coalton:coalton
                   (coalton:match (coalton:lisp (coalton:-> (coalton:List effect:RawVal)) () entries)
                     ((coalton:Nil) coalton:False)
                     ((coalton:Cons coalton:_ coalton:_) coalton:True)))
            do (let* ((entry (coalton:coalton
                              (coalton:match (coalton:lisp (coalton:-> (coalton:List effect:RawVal)) () entries)
                                ((coalton:Cons x coalton:_) x)
                                ((coalton:Nil) (coalton:lisp (coalton:-> effect:RawVal) () nil)))))
                      (rid     (coalton:call-coalton-function effect-ring:ring-route-id entry))
                      (rname   (coalton:call-coalton-function effect-ring:ring-route-name entry))
                      (pattern (coalton:call-coalton-function effect-ring:ring-route-pattern entry))
                      (m-str   (coalton:call-coalton-function
                                effect-server:server-method->string
                                (coalton:call-coalton-function effect-ring:ring-route-method entry)))
                      (ws-p    (coalton:call-coalton-function effect-ring:ring-route-websocket? entry))
                      (flags   (if ws-p effect-server-internal:+mandrill-route-flag-websocket+ 0)))
                 (let ((st (effect-server-internal:server-register-route
                            rt-raw rid rname pattern m-str :flags flags)))
                   (unless (= st effect-internal:+mandrill-status-ok+)
                     (error "effect-ring: server-register-route ~S (~S) failed (status=~D)" rname pattern st)))
                 (when route-id->name
                   (setf (gethash rid route-id->name) rname))
                 (setf entries
                       (coalton:coalton
                        (coalton:match (coalton:lisp (coalton:-> (coalton:List effect:RawVal)) () entries)
                          ((coalton:Cons coalton:_ xs) xs)
                          ((coalton:Nil) coalton:Nil)))))))))

(defun bootstrap-ring-web-runtime! (rt-raw web-config)
  "Configure Rust `WebSubsystemState` when a `:web-config` plist is supplied to `ring:serve`."
  (when web-config
    (let ((flags 0))
      (when (getf web-config :csp-nonce)   (setf flags (logior flags effect-server-web-internal:+mandrill-web-flag-csp-nonce+)))
      (when (getf web-config :hsts)        (setf flags (logior flags effect-server-web-internal:+mandrill-web-flag-hsts+)))
      (when (getf web-config :compression) (setf flags (logior flags effect-server-web-internal:+mandrill-web-flag-compression+)))
      (when (getf web-config :cors)        (setf flags (logior flags effect-server-web-internal:+mandrill-web-flag-cors+)))
      (when (getf web-config :etag)        (setf flags (logior flags effect-server-web-internal:+mandrill-web-flag-etag+)))
      (let ((st (effect-server-web-internal:web-configure
                 rt-raw
                 :feature-flags flags
                 :hsts-max-age-secs (or (getf web-config :hsts-max-age) 0)
                 :max-body-bytes (or (getf web-config :max-body-bytes) 0)
                 :csp-policy (or (getf web-config :csp-policy) "")
                 :cors-origin (or (getf web-config :cors-origin) "")
                 :static-dir (or (getf web-config :static-dir) "")
                 :default-locale (or (getf web-config :default-locale) "en-US"))))
        (unless (= st effect-internal:+mandrill-status-ok+)
          (error "effect-ring: web-configure failed (status=~D)" st))))))

(defun bootstrap-ring-telemetry-runtime! (rt-raw telemetry-plist)
  "Validate declarative `:telemetry` plist via ACL2 Domain 14 `validate-telemetry-config`
   and configure Rust `effect_otel` + `effect_tracing` via `effect-otel-internal:otel-configure-runtime`."
  (when telemetry-plist
    (let* ((service-name       (getf telemetry-plist :service-name "effect-ring"))
           (log-filter         (getf telemetry-plist :log-filter "info"))
           (otlp-endpoint      (getf telemetry-plist :otlp-endpoint ""))
           (log-routing        (getf telemetry-plist :log-routing :native-events-as-logs))
           (exporter           (getf telemetry-plist :exporter :ring-only))
           (shutdown-budget-ms (getf telemetry-plist :shutdown-budget-ms
                                     effect-otel-internal:+default-otel-shutdown-budget-ms+))
           (batch-queue        (getf telemetry-plist :batch-queue
                                     effect-otel-internal:+default-otel-batch-queue+))
           (batch-size         (getf telemetry-plist :batch-size
                                     effect-otel-internal:+default-otel-batch-size+))
           (trace-event-ring   (not (null (getf telemetry-plist :trace-event-ring nil))))
           (console-output     (not (null (getf telemetry-plist :console-output nil))))
           (json-format        (not (null (getf telemetry-plist :json-format nil))))
           (flush-before-shutdown (not (null (getf telemetry-plist :flush-before-shutdown t))))
           (check              (mandrill-formal-kernels:validate-telemetry-config
                                service-name log-filter log-routing exporter
                                shutdown-budget-ms batch-queue batch-size
                                effect-otel-internal:+default-otel-record-bytes+
                                effect-otel-internal:+default-otel-max-concurrent-exports+
                                effect-otel-internal:+default-otel-metric-interval-ms+
                                effect-otel-internal:+default-otel-metric-series+)))
      (unless (eq (first check) :ok)
        (error "effect-ring: invalid :telemetry config (~S)" (second check)))
      (let ((ep-check (mandrill-formal-kernels:validate-otlp-exporter-endpoint
                       exporter otlp-endpoint)))
        (unless (eq (first ep-check) :ok)
          (error "effect-ring: invalid :otlp-endpoint (~S), got ~S"
                 (second ep-check) otlp-endpoint))
        (let ((st (effect-otel-internal:otel-configure-runtime
                   rt-raw
                   :service-name service-name
                   :filter-directives log-filter
                   :otlp-endpoint (second ep-check)
                   :log-routing log-routing
                   :exporter-kind exporter
                   :shutdown-budget-ms shutdown-budget-ms
                   :batch-queue batch-queue
                   :batch-size batch-size
                   :trace-event-ring trace-event-ring
                   :console-output console-output
                   :json-format json-format
                   :flush-before-shutdown flush-before-shutdown)))
          (unless (= st effect-internal:+mandrill-status-ok+)
            (error "effect-ring: otel-configure-runtime failed (status=~D)" st))
          st)))))

(defun %fork-ws-listener-effect (sched env conn-id listener sock phase opt-eff)
  (multiple-value-bind (present-p eff) (%unwrap-coalton-opt opt-eff)
    (when present-p
      (let ((fiber (effect-internal:scheduler-fork-effect sched eff env)))
        (effect-internal:fiber-register-waiter
         fiber
         (lambda (ex)
           (multiple-value-bind (tag payload) (effect-internal:inspect-exit ex)
             (cond
               ((or (eq tag :succeeded) (eq tag :interrupted))
                nil)
               ((and (eq tag :failed) (not (string= phase "on-error")))
                (let ((err-opt (coalton:call-coalton-function
                                effect-ring::%ws-run-on-error listener sock payload)))
                  (%fork-ws-listener-effect sched env conn-id listener sock "on-error" err-opt)))
               (t
                (multiple-value-bind (hi lo sid parent-sid)
                    (effect-internal::%fiber-active-trace-quad fiber)
                  (mandrill-ffi:otel-log-structured
                   (effect-internal:scheduler-runtime-handle sched)
                   mandrill-ffi:+mandrill-otel-log-error+
                   "effect_ring::ws"
                   "ring.ws.failed"
                   (format nil "phase=~A conn_id=~D tag=~A" phase conn-id tag)
                   :trace-id-hi hi
                   :trace-id-lo lo
                   :span-id sid
                   :parent-span-id parent-sid)))))))))))

(defun %log-ring-error (rt-raw target event-name message &optional fiber)
  "Emit a structured ERROR diagnostic without throwing into teardown or settlement paths."
  (when rt-raw
    (multiple-value-bind (hi lo sid parent-sid)
        (if fiber
            (effect-internal::%fiber-active-trace-quad fiber)
            (values 0 0 0 0))
      (mandrill-ffi:otel-log-structured
       rt-raw
       mandrill-ffi:+mandrill-otel-log-error+
       target
       event-name
       message
       :trace-id-hi hi
       :trace-id-lo lo
       :span-id sid
       :parent-span-id parent-sid))))

(defun %read-and-release-event-octets (rt-raw ev)
  (let ((payload-id  (effect-internal:runtime-event-aux-id ev))
        (payload-ptr (effect-internal:runtime-event-payload-ptr ev))
        (payload-len (effect-internal:runtime-event-payload-len ev)))
    (unwind-protect
         (if (and payload-ptr (plusp payload-len))
             (effect-internal:read-foreign-octets payload-ptr payload-len)
             (effect-internal:make-empty-octets))
      (when (plusp payload-id)
        (handler-case (effect-internal:event-release-payload rt-raw payload-id)
          (error (c)
            (%log-ring-error rt-raw "effect_ring::event" "ring.event.release_failed"
                             (format nil "kind=octets payload_id=~D err=~A" payload-id c))))))))

(defun %read-and-release-event-utf8 (rt-raw ev)
  (let ((payload-id  (effect-internal:runtime-event-aux-id ev))
        (payload-ptr (effect-internal:runtime-event-payload-ptr ev))
        (payload-len (effect-internal:runtime-event-payload-len ev)))
    (unwind-protect
         (if (and payload-ptr (plusp payload-len))
             (effect-internal:read-foreign-utf8-string payload-ptr payload-len)
             "")
      (when (plusp payload-id)
        (handler-case (effect-internal:event-release-payload rt-raw payload-id)
          (error (c)
            (%log-ring-error rt-raw "effect_ring::event" "ring.event.release_failed"
                             (format nil "kind=utf8 payload_id=~D err=~A" payload-id c))))))))

(defun %exit-tag->kernel-channel (tag)
  (case tag
    (:succeeded           :succeeded)
    (:failed              :failed)
    (:defected            :defected)
    (:interrupted         :interrupted)
    (:finalization-failed :fin-failed)
    (otherwise            :defected)))

(defun %normalized-route-label (ring-req)
  "Return resolved route name if present, else request path without any query string."
  (multiple-value-bind (has-rname rname)
      (%unwrap-coalton-opt
       (coalton:call-coalton-function
        effect-ring:req-ext-get
        (coalton:coalton effect-ring:+key-route-name+)
        ring-req))
    (if (and has-rname (stringp rname) (plusp (length rname)))
        rname
        (let* ((uri (coalton:call-coalton-function effect-ring:req-uri ring-req))
               (qpos (and (stringp uri) (position #\? uri))))
          (cond
            ((not (stringp uri)) "/")
            (qpos (subseq uri 0 qpos))
            (t uri))))))

(defun %emit-ring-access-log (rt-raw fiber method-str route-label status-code started-at)
  "Emit structured `ring.access` INFO log ONLY when Rust's live filter admits `effect_ring::access`."
  (when (mandrill-ffi:otel-filter-allows
         rt-raw "effect_ring::access" mandrill-ffi:+mandrill-otel-log-info+)
    (multiple-value-bind (hi lo sid parent-sid)
        (effect-internal::%fiber-active-trace-quad fiber)
      (let ((dur-ms (max 0 (floor (* 1000 (- (get-internal-real-time) started-at))
                                  internal-time-units-per-second))))
        (mandrill-ffi:otel-log-structured
         rt-raw
         mandrill-ffi:+mandrill-otel-log-info+
         "effect_ring::access"
         "ring.access"
         (format nil "method=~A route=~A status=~D dur_ms=~D"
                 method-str route-label status-code dur-ms)
         :trace-id-hi hi
         :trace-id-lo lo
         :span-id sid
         :parent-span-id parent-sid)))))

(defun make-ring-event-handler (rt-raw sched handler env
                                &key route-id->name
                                     request-transform-fn
                                     dispatch-commit-fn
                                     lifecycle-trace-hook
                                     shutdown-hook-out)
  "Build the single unified unsolicited `EventRing` dispatcher for HTTP/1.1,
   Streaming, Suspense, SSE, Ring SPEC §3 WebSockets (`WsConnect`, `WsMessageText`,
   `WsMessageBytes`, `WsPing`, `WsPong`, `WsDisconnect`), and `HttpClientDisconnect`.
   State transitions are driven directly by the ACL2 guard-verified
   `mandrill-formal-kernels:lifecycle-step` reducer."
  (let* ((resolved-handler (resolve-coalton-fn handler))
         (custom-commit-p (not (null dispatch-commit-fn)))
         (commit-runner
           (or dispatch-commit-fn
               (lambda (req-id ring-req)
                 (coalton:call-coalton-function
                  effect-ring::%dispatch-and-commit-ring-env-status
                  resolved-handler req-id ring-req))))
         (in-flight-fibers (make-hash-table :test 'eql))
         (req-lifecycles   (make-hash-table :test 'eql))
         (in-flight-lock   (bt:make-lock "ring-in-flight"))
         (ws-sessions      (make-hash-table :test 'eql))
         (ws-lock          (bt:make-lock "ring-ws-sessions")))
    (labels ((advance-lifecycle! (req-id ev)
               (let ((hook lifecycle-trace-hook)
                     (prev nil)
                     (next nil)
                     (actions nil))
                 (bt:with-lock-held (in-flight-lock)
                   (setf prev (or (gethash req-id req-lifecycles)
                                  (mandrill-formal-kernels:initial-lifecycle-state)))
                   (let ((res (mandrill-formal-kernels:lifecycle-step prev ev)))
                     (setf next (car res)
                           actions (cdr res))
                     (if (and (not (mandrill-formal-kernels:lifecycle-state-active-occupied-p next))
                              (not (mandrill-formal-kernels:lifecycle-state-fiber-tracked-p next))
                              (not (mandrill-formal-kernels:lifecycle-state-ws-open-p next))
                              (member (mandrill-formal-kernels:lifecycle-state-request-phase next)
                                      '(:finished-clean :abandoned) :test #'eq))
                         (remhash req-id req-lifecycles)
                         (setf (gethash req-id req-lifecycles) next))))
                 (when hook
                   (funcall hook req-id prev ev next actions))
                 (values next actions)))
             (track-fiber (req-id fiber)
               (bt:with-lock-held (in-flight-lock)
                 (setf (gethash req-id in-flight-fibers) fiber)))
             (untrack-fiber (req-id)
               (bt:with-lock-held (in-flight-lock)
                 (remhash req-id in-flight-fibers)))
             (cancel-fiber (req-id)
               (advance-lifecycle! req-id '(:client-disconnect))
               (let ((f (bt:with-lock-held (in-flight-lock)
                          (prog1 (gethash req-id in-flight-fibers)
                            (remhash req-id in-flight-fibers)))))
                 (when f
                   (handler-case (effect-internal:fiber-interrupt f)
                     (error (c)
                       (%log-ring-error rt-raw "effect_ring::dispatch" "ring.fiber.interrupt_failed"
                                        (format nil "req_id=~D err=~A" req-id c) f))))))
             (notify-server-shutdown! ()
               (let ((ids nil))
                 (bt:with-lock-held (in-flight-lock)
                   (maphash (lambda (k _v) (declare (ignore _v)) (push k ids)) req-lifecycles))
                 (dolist (rid ids)
                   (advance-lifecycle! rid '(:server-shutdown)))))
             (put-ws (conn-id entry)
               (bt:with-lock-held (ws-lock)
                 (setf (gethash conn-id ws-sessions) entry)))
             (get-ws (conn-id)
               (bt:with-lock-held (ws-lock)
                 (gethash conn-id ws-sessions)))
             (pop-ws (conn-id)
               (bt:with-lock-held (ws-lock)
                 (prog1 (gethash conn-id ws-sessions)
                   (remhash conn-id ws-sessions))))
             (dispatch-http-or-ws-request (req-id is-ws-event-p)
               (advance-lifecycle! req-id (if is-ws-event-p '(:admit-ws) '(:admit-http)))
               (let ((active-fiber nil)
                     (started-at (get-internal-real-time)))
                 (handler-case
                     (multiple-value-bind (snap-st snap)
                         (effect-server-internal:http-request-snapshot rt-raw req-id)
                       (if (= snap-st effect-internal:+mandrill-status-ok+)
                           (let* ((method-str (effect-server-internal:http-request-snapshot-info-method snap))
                                  (base-req (snapshot->ring-request req-id snap :route-id->name route-id->name))
                                  (ring-req (if request-transform-fn
                                                (funcall request-transform-fn base-req)
                                                base-req))
                                  (route-label (%normalized-route-label base-req))
                                  (eff      (funcall commit-runner req-id ring-req))
                                  (fiber    (effect-internal:scheduler-fork-effect sched eff env)))
                             (setf active-fiber fiber)
                             (track-fiber req-id fiber)
                             (effect-internal:fiber-register-waiter
                              fiber
                              (lambda (ex)
                                (untrack-fiber req-id)
                                (multiple-value-bind (tag payload) (effect-internal:inspect-exit ex)
                                  (let ((ch (%exit-tag->kernel-channel tag)))
                                    (cond
                                      ((eq tag :succeeded)
                                       (let ((status-code 200)
                                             (ws-opt payload))
                                         (unless custom-commit-p
                                           (setf status-code
                                                 (coalton:coalton
                                                  (coalton:match
                                                      (coalton:lisp
                                                          (coalton:-> (coalton-prelude:Tuple coalton:U16 effect:RawVal))
                                                          () payload)
                                                    ((coalton-prelude:Tuple st coalton:_) st)))
                                                 ws-opt
                                                 (coalton:coalton
                                                  (coalton:match
                                                      (coalton:lisp
                                                          (coalton:-> (coalton-prelude:Tuple coalton:U16 effect:RawVal))
                                                          () payload)
                                                    ((coalton-prelude:Tuple coalton:_ w) w)))))
                                         (multiple-value-bind (ws-p pair) (%unwrap-coalton-opt ws-opt)
                                           (if ws-p
                                               (progn
                                                 (advance-lifecycle! req-id '(:ws-upgrade))
                                                 (advance-lifecycle! req-id '(:fiber-exit :succeeded))
                                                 (%emit-ring-access-log rt-raw fiber method-str route-label 101 started-at)
                                                 (let* ((listener (coalton:coalton
                                                                   (coalton:match (coalton:lisp (coalton:-> (coalton-prelude:Tuple effect:RawVal effect:RawVal)) () pair)
                                                                     ((coalton-prelude:Tuple l coalton:_) l))))
                                                        (proto    (coalton:coalton
                                                                   (coalton:match (coalton:lisp (coalton:-> (coalton-prelude:Tuple effect:RawVal effect:RawVal)) () pair)
                                                                     ((coalton-prelude:Tuple coalton:_ p) p))))
                                                        (sock     (coalton:call-coalton-function
                                                                   effect-ring::%make-ws-socket-sync req-id proto)))
                                                   (put-ws req-id (cons listener sock))
                                                   (%fork-ws-listener-effect
                                                    sched env req-id listener sock "on-open"
                                                    (coalton:call-coalton-function
                                                     effect-ring::%ws-run-on-open listener sock))))
                                               (progn
                                                 (advance-lifecycle! req-id (list :respond-finite status-code))
                                                 (advance-lifecycle! req-id '(:fiber-exit :succeeded))
                                                 (%emit-ring-access-log rt-raw fiber method-str route-label status-code started-at))))))
                                      (t
                                       ;; Governed strictly by ACL2 guard-verified `lifecycle-step`:
                                       ;; `:interrupted` NEVER emits `:log-error` or `:write-500-fallback`;
                                       ;; already-settled/abandoned requests NEVER double-emit `:write-500-fallback`.
                                       (multiple-value-bind (_next actions)
                                           (advance-lifecycle! req-id (list :fiber-exit ch))
                                         (declare (ignore _next))
                                         (unless (eq tag :interrupted)
                                           (%emit-ring-access-log rt-raw fiber method-str route-label 500 started-at))
                                         (when (member :log-error actions :test #'eq)
                                           (multiple-value-bind (hi lo sid parent-sid)
                                               (effect-internal::%fiber-active-trace-quad fiber)
                                             (mandrill-ffi:otel-log-structured
                                              rt-raw
                                              mandrill-ffi:+mandrill-otel-log-error+
                                              "effect_ring::dispatch"
                                              "ring.dispatch.failed"
                                              (format nil "kind=~A req_id=~D tag=~A"
                                                      (if is-ws-event-p "ws-connect" "request") req-id tag)
                                              :trace-id-hi hi
                                              :trace-id-lo lo
                                              :span-id sid
                                              :parent-span-id parent-sid)))
                                         (when (member :write-500-fallback actions :test #'eq)
                                           (handler-case
                                               (effect-server-internal:http-respond-bytes
                                                rt-raw req-id 500 (effect-internal:string->octets "Internal Server Error")
                                                :content-type "text/plain; charset=utf-8")
                                             (error (c)
                                               (%log-ring-error rt-raw "effect_ring::dispatch" "ring.dispatch.fallback_500_failed"
                                                                (format nil "req_id=~D phase=exit err=~A" req-id c) fiber))))))))))))
                           (multiple-value-bind (_next actions)
                               (advance-lifecycle! req-id '(:fiber-exit :defected))
                             (declare (ignore _next))
                             (when (member :write-500-fallback actions :test #'eq)
                               (handler-case
                                   (effect-server-internal:http-respond-bytes
                                    rt-raw req-id 500 (effect-internal:string->octets "Request Snapshot Error")
                                    :content-type "text/plain; charset=utf-8")
                                 (error (c)
                                   (%log-ring-error rt-raw "effect_ring::dispatch" "ring.dispatch.fallback_500_failed"
                                                    (format nil "req_id=~D phase=snapshot err=~A" req-id c))))))))
                   (error (c)
                     (multiple-value-bind (_next actions)
                         (advance-lifecycle! req-id '(:fiber-exit :defected))
                       (declare (ignore _next))
                       (when (member :log-error actions :test #'eq)
                         (multiple-value-bind (hi lo sid parent-sid)
                             (effect-internal::%fiber-active-trace-quad active-fiber)
                           (mandrill-ffi:otel-log-structured
                            rt-raw
                            mandrill-ffi:+mandrill-otel-log-error+
                            "effect_ring::dispatch"
                            "ring.dispatch.error"
                            (format nil "req_id=~D err=~A" req-id c)
                            :trace-id-hi hi
                            :trace-id-lo lo
                            :span-id sid
                            :parent-span-id parent-sid)))
                       (when (member :write-500-fallback actions :test #'eq)
                         (handler-case
                             (effect-server-internal:http-respond-bytes
                              rt-raw req-id 500 (effect-internal:string->octets "Internal Server Error")
                              :content-type "text/plain; charset=utf-8")
                           (error (fallback-err)
                             (%log-ring-error rt-raw "effect_ring::dispatch" "ring.dispatch.fallback_500_failed"
                                              (format nil "req_id=~D phase=error err=~A" req-id fallback-err) active-fiber))))))))))
      (when (consp shutdown-hook-out)
        (setf (car shutdown-hook-out) #'notify-server-shutdown!))
      (lambda (ev)
        (let ((kind (effect-internal:runtime-event-kind ev)))
          (cond
            ((= kind effect-internal:+mandrill-event-http-request+)
             (dispatch-http-or-ws-request (effect-internal:runtime-event-resource-id ev) nil))
            ((= kind effect-internal:+mandrill-event-ws-connect+)
             (dispatch-http-or-ws-request (effect-internal:runtime-event-resource-id ev) t))
            ((= kind effect-internal:+mandrill-event-http-client-disconnect+)
             (cancel-fiber (effect-internal:runtime-event-resource-id ev)))
            ((= kind effect-internal:+mandrill-event-ws-message-text+)
             (let* ((conn-id (effect-internal:runtime-event-resource-id ev))
                    (text    (%read-and-release-event-utf8 rt-raw ev))
                    (entry   (get-ws conn-id)))
               (when entry
                 (%fork-ws-listener-effect
                  sched env conn-id (car entry) (cdr entry) "on-message"
                  (coalton:call-coalton-function
                   effect-ring::%ws-run-on-message (car entry) (cdr entry) text)))))
            ((= kind effect-internal:+mandrill-event-ws-message-bytes+)
             (let* ((conn-id (effect-internal:runtime-event-resource-id ev))
                    (octs    (%read-and-release-event-octets rt-raw ev))
                    (entry   (get-ws conn-id)))
               (when entry
                 (%fork-ws-listener-effect
                  sched env conn-id (car entry) (cdr entry) "on-bytes"
                  (coalton:call-coalton-function
                   effect-ring::%ws-run-on-bytes (car entry) (cdr entry) octs)))))
            ((= kind effect-internal:+mandrill-event-ws-ping+)
             (let* ((conn-id (effect-internal:runtime-event-resource-id ev))
                    (octs    (%read-and-release-event-octets rt-raw ev))
                    (entry   (get-ws conn-id)))
               (when entry
                 (%fork-ws-listener-effect
                  sched env conn-id (car entry) (cdr entry) "on-ping"
                  (coalton:call-coalton-function
                   effect-ring::%ws-run-on-ping (car entry) (cdr entry) octs)))))
            ((= kind effect-internal:+mandrill-event-ws-pong+)
             (let* ((conn-id (effect-internal:runtime-event-resource-id ev))
                    (octs    (%read-and-release-event-octets rt-raw ev))
                    (entry   (get-ws conn-id)))
               (when entry
                 (%fork-ws-listener-effect
                  sched env conn-id (car entry) (cdr entry) "on-pong"
                  (coalton:call-coalton-function
                   effect-ring::%ws-run-on-pong (car entry) (cdr entry) octs)))))
            ((= kind effect-internal:+mandrill-event-ws-disconnect+)
             (let* ((conn-id (effect-internal:runtime-event-resource-id ev))
                    (entry   (pop-ws conn-id)))
               (advance-lifecycle! conn-id '(:ws-close))
               (when entry
                 (%fork-ws-listener-effect
                  sched env conn-id (car entry) (cdr entry) "on-close"
                  (coalton:call-coalton-function
                   effect-ring::%ws-run-on-close (car entry) (cdr entry) 1000 "")))))))))))

(defstruct (ring-server (:constructor %make-ring-server))
  (port 0 :type fixnum)
  (runtime-handle nil)
  (scheduler nil)
  (env nil)
  (on-stop nil)
  (shutdown-lifecycle-fn nil)
  (closed nil :type boolean))

(defun effect-ring:server-port (srv) (ring-server-port srv))

(defun effect-ring:close! (srv)
  "Deterministically stop `ring-server` SRV, run optional `:on-stop` cleanup, and audit
   0 leaked bytes / 0 unsettled handles via `MandrillShutdownReport`."
  (when (and srv (not (ring-server-closed srv)))
    (setf (ring-server-closed srv) t)
    (let ((sched (ring-server-scheduler srv))
          (rt-h  (ring-server-runtime-handle srv))
          (stop  (ring-server-on-stop srv))
          (sd-fn (ring-server-shutdown-lifecycle-fn srv)))
      (let ((rt-raw (and rt-h (coalton:call-coalton-function effect:runtime-handle-raw rt-h))))
        (when sd-fn
          (handler-case (funcall sd-fn)
            (error (c)
              (%log-ring-error rt-raw "effect_ring::server" "ring.close.shutdown_hook_failed"
                               (format nil "err=~A" c)))))
        (when sched
          (handler-case (effect-internal:scheduler-stop sched t)
            (error (c)
              (%log-ring-error rt-raw "effect_ring::server" "ring.close.scheduler_stop_failed"
                               (format nil "err=~A" c)))))
        (when stop
          (handler-case (funcall stop)
            (error (c)
              (%log-ring-error rt-raw "effect_ring::server" "ring.close.on_stop_failed"
                               (format nil "err=~A" c))))))
      (let ((report (unwrap-coalton-result
                     (coalton:call-coalton-function effect:runtime-destroy rt-h)
                     "ring:close!: runtime-destroy")))
        (unless (coalton:call-coalton-function effect:shutdown-report-clean? report)
          (error "ring:close!: teardown leak detected (status=~D leaked=~D unsettled=~D)"
                 (coalton:call-coalton-function effect:shutdown-report-status report)
                 (coalton:call-coalton-function effect:shutdown-report-leaked-bytes report)
                 (coalton:call-coalton-function effect:shutdown-report-unsettled-handles report)))
        report))))

(defun extract-bind-host (bind-addr)
  "Extract the host portion of a `host:port` bind address string."
  (let ((colon (position #\: bind-addr :from-end t)))
    (if (and colon (plusp colon))
        (subseq bind-addr 0 colon)
        "127.0.0.1")))

(defun effect-ring:serve (handler &key budget (bind-addr "127.0.0.1:8080")
                                       routes web-config telemetry (locale-default "en-US")
                                       (workers 2) (batch-size 16) (poll-timeout-ms 25)
                                       (block nil) (reopen-runtime nil)
                                       env-fn bootstrap-fn request-transform-fn
                                       dispatch-commit-fn unsolicited-handler
                                       lifecycle-trace-hook
                                       on-ready on-stop
                                       (banner-name "effect-ring"))
  "Start a live Ring Spec 1.5.1 HTTP/1.1 + Streaming + SSE + WebSocket server over
   Rust `EventRing` + `FiberScheduler`. Returns a `ring-server` handle (when `:block nil`)
   or blocks until `SIGINT` and tears down with strict 0-leak audit (when `:block t`)."
  (unless budget
    (error "ring:serve requires explicit verified :budget (zero magic budgets)"))
  (when reopen-runtime (effect-internal:reopen-runtime-library))
  (let* ((rt-handle (unwrap-coalton-result
                     (coalton:call-coalton-function effect:runtime-create budget)
                     "ring:serve: runtime-create"))
         (rt-raw    (coalton:call-coalton-function effect:runtime-handle-raw rt-handle))
         (cancel-tok (new-coalton-cancel-token))
         (route-id->name (make-hash-table :test 'eql))
         (sched (effect-internal:make-scheduler rt-raw workers batch-size poll-timeout-ms))
         (started nil)
         (server-handle nil))
    (handler-bind
        ((error (lambda (c)
                  (declare (ignore c))
                  (unless server-handle
                    (when started
                      (handler-case (effect-internal:scheduler-stop sched t)
                        (error (stop-err)
                          (%log-ring-error rt-raw "effect_ring::server" "ring.serve.rollback_scheduler_stop_failed"
                                           (format nil "err=~A" stop-err)))))
                    (when on-stop
                      (handler-case (funcall on-stop)
                        (error (stop-err)
                          (%log-ring-error rt-raw "effect_ring::server" "ring.serve.rollback_on_stop_failed"
                                           (format nil "err=~A" stop-err)))))
                    (handler-case (coalton:call-coalton-function effect:runtime-destroy rt-handle)
                      (error (destroy-err)
                        (%log-ring-error rt-raw "effect_ring::server" "ring.serve.rollback_destroy_failed"
                                         (format nil "err=~A" destroy-err))))))))
      (when routes
        (register-ring-routes! rt-raw routes route-id->name))
      (when web-config
        (bootstrap-ring-web-runtime! rt-raw web-config))
      (when telemetry
        (bootstrap-ring-telemetry-runtime! rt-raw telemetry)
        (let ((otlp-fn (getf telemetry :otlp-handler)))
          (when otlp-fn
            (effect-internal:scheduler-register-otlp-handler
             sched
             (effect-otel-internal:make-cl-otlp-event-handler rt-raw otlp-fn)))))
      (when bootstrap-fn
        (funcall bootstrap-fn rt-handle rt-raw cancel-tok route-id->name))
      (effect-internal:scheduler-start sched)
      (setf started t)
      (let* ((live-env (if env-fn
                           (funcall env-fn rt-handle rt-raw sched cancel-tok)
                           (coalton:call-coalton-function
                            effect-ring:%make-ring-env rt-handle cancel-tok locale-default)))
             (shutdown-hook-cell (list nil))
             (ev-handler (or unsolicited-handler
                             (make-ring-event-handler
                              rt-raw sched handler live-env
                              :route-id->name route-id->name
                              :request-transform-fn request-transform-fn
                              :dispatch-commit-fn dispatch-commit-fn
                              :lifecycle-trace-hook lifecycle-trace-hook
                              :shutdown-hook-out shutdown-hook-cell))))
        (effect-internal:scheduler-register-unsolicited-handler sched ev-handler)
        (multiple-value-bind (lst port)
            (effect-server-internal:server-start-listener rt-raw bind-addr)
          (unless (= lst effect-internal:+mandrill-status-ok+)
            (error "ring:serve: server-start-listener failed for ~S (status=~D)" bind-addr lst))
          (setf server-handle
                (%make-ring-server :port port :runtime-handle rt-handle
                                   :scheduler sched :env live-env :on-stop on-stop
                                   :shutdown-lifecycle-fn (car shutdown-hook-cell)))
          (when on-ready (funcall on-ready port rt-raw sched))
          (if block
              (unwind-protect
                   (progn
                     (format t "~&[~A] Listening on http://~A:~D~%"
                             banner-name (extract-bind-host bind-addr) port)
                     (finish-output)
                     (handler-case
                         (loop while (effect-internal:scheduler-running-p sched) do (sleep 0.05))
                       (sb-sys:interactive-interrupt () nil))
                     port)
                (effect-ring:close! server-handle))
              server-handle))))))

(defmacro effect-ring:with-server ((srv-var handler &rest serve-keys) &body body)
  "Start a live Ring server bound to SRV-VAR and deterministically `ring:close!` it on exit."
  `(let ((,srv-var (effect-ring:serve ,handler ,@serve-keys :block nil)))
     (unwind-protect
          (progn ,@body)
       (effect-ring:close! ,srv-var))))
