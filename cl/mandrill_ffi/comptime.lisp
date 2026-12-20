;;;; Compile-time / macroexpansion-time CFFI bindings to host-only `libmandrill_comptime_v1`.
;;;;
;;;; NEVER linked into shipping production binaries (`close-for-image-dump` closes
;;;; `libmandrill-comptime` and `reopen-runtime-library` reopens ONLY `libmandrill-runtime`).

(in-package #:mandrill-ffi)

;; Compile-Time Conditions & Migration Struct -------------------------------

(define-condition mandrill-compile-error (error)
  ((diagnostic :initarg :diagnostic :reader mandrill-compile-error-diagnostic))
  (:report (lambda (c s)
             (format s "Mandrill compile-time verification failed: ~A"
                     (mandrill-compile-error-diagnostic c)))))

(define-condition mandrill-sql-compile-error (mandrill-compile-error) ()
  (:report (lambda (c s)
             (format s "Compile-time Turso SQL verification failed: ~A"
                     (mandrill-compile-error-diagnostic c)))))

(define-condition mandrill-budget-compile-error (mandrill-compile-error) ()
  (:report (lambda (c s)
             (format s "Compile-time memory budget verification failed: ~A"
                     (mandrill-compile-error-diagnostic c)))))

(define-condition mandrill-vite-compile-error (mandrill-compile-error)
  ((error-code :initarg :error-code :initform nil :reader vite-error-code))
  (:report (lambda (c s)
             (format s "Compile-time Vite asset verification failed (code ~A): ~A"
                     (vite-error-code c) (mandrill-compile-error-diagnostic c)))))

(defun sql-error-diagnostic (condition)    (mandrill-compile-error-diagnostic condition))
(defun budget-error-diagnostic (condition) (mandrill-compile-error-diagnostic condition))
(defun vite-error-diagnostic (condition)   (mandrill-compile-error-diagnostic condition))

(defstruct sql-migration-spec
  (version 0 :type integer)
  (description "" :type string)
  (up-sql "" :type string)
  (down-sql "" :type string)
  (reversible t :type boolean)
  (no-tx nil :type boolean))

;; Raw `libmandrill_comptime_v1` C-ABI Entrypoints --------------------------

(cffi:defcfun ("mandrill_comptime_query_demand_v1" %comptime-query-demand
               :library libmandrill-comptime) :int64
  (bridge-id :uint64) (cap-ptr :pointer) (cap-len :uint64)
  (out-u64-pair :pointer) (err-ptr :pointer) (err-cap :uint64))

(cffi:defcfun ("mandrill_comptime_turso_verify_v1" %comptime-turso-verify
               :library libmandrill-comptime) :int64
  (req-ptr :pointer) (req-len :uint64)
  (out-meta :pointer) (out-meta-cap :uint64)
  (err-ptr :pointer) (err-cap :uint64))

(cffi:defcfun ("mandrill_comptime_vite_resolve_url_v1" %comptime-vite-resolve-url
               :library libmandrill-comptime) :int64
  (static-dir-ptr :pointer) (static-dir-len :uint64)
  (logical-key-ptr :pointer) (logical-key-len :uint64)
  (out-ptr :pointer) (out-cap :uint64))

(cffi:defcfun ("mandrill_comptime_vite_read_asset_v1" %comptime-vite-read-asset
               :library libmandrill-comptime) :int64
  (static-dir-ptr :pointer) (static-dir-len :uint64)
  (index :uint64) (kind :uint64)
  (out-ptr :pointer) (out-cap :uint64))

(cffi:defcfun ("mandrill_comptime_vite_resolve_full_url_v1" %comptime-vite-resolve-full-url
               :library libmandrill-comptime) :int32
  (static-dir-ptr :pointer) (static-dir-len mandrill-usize)
  (prefix-ptr :pointer) (prefix-len mandrill-usize)
  (key-ptr :pointer) (key-len mandrill-usize)
  (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)
  (err-ptr :pointer) (err-cap mandrill-usize) (err-len :pointer))

(cffi:defcfun ("mandrill_comptime_parse_route_pattern_v1" %comptime-parse-route-pattern
               :library libmandrill-comptime) :int32
  (prefix-ptr :pointer) (prefix-len mandrill-usize)
  (pattern-ptr :pointer) (pattern-len mandrill-usize)
  (out-sig-ptr :pointer) (out-sig-cap mandrill-usize) (out-sig-len :pointer)
  (out-params-ptr :pointer) (out-params-cap mandrill-usize) (out-params-len :pointer)
  (out-flags :pointer)
  (err-ptr :pointer) (err-cap mandrill-usize) (err-len :pointer))

(cffi:defcfun ("mandrill_comptime_validate_pipeline_stage_v1" %comptime-validate-pipeline-stage
               :library libmandrill-comptime) :int32
  (phase-code :uint32)
  (name-ptr :pointer) (name-len mandrill-usize)
  (key-ptr :pointer) (key-len mandrill-usize)
  (val-ptr :pointer) (val-len mandrill-usize)
  (err-ptr :pointer) (err-cap mandrill-usize) (err-len :pointer))

(cffi:defcfun ("mandrill_comptime_canonicalize_bcp47_v1" %comptime-canonicalize-bcp47
               :library libmandrill-comptime) :int32
  (raw-ptr :pointer) (raw-len mandrill-usize)
  (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)
  (err-ptr :pointer) (err-cap mandrill-usize) (err-len :pointer))

(cffi:defcfun ("mandrill_comptime_validate_html_ident_v1" %comptime-validate-html-ident
               :library libmandrill-comptime) :int32
  (kind :uint32)
  (ident-ptr :pointer) (ident-len mandrill-usize)
  (out-is-void :pointer)
  (err-ptr :pointer) (err-cap mandrill-usize) (err-len :pointer))

(cffi:defcfun ("mandrill_comptime_parse_json_tlv_v1" %comptime-parse-json-tlv
               :library libmandrill-comptime) :int32
  (json-ptr :pointer) (json-len mandrill-usize)
  (max-depth :uint32)
  (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)
  (err-ptr :pointer) (err-cap mandrill-usize) (err-len :pointer))

;; Standard 4 KiB OS page ceiling for host compile-time diagnostic error messages.
(defconstant +comptime-default-error-buffer-bytes+ 4096)

;; 1. Demand Calculators ----------------------------------------------------

(defun query-bridge-demand (bridge-id cap-ptr cap-len &key (error-buffer-bytes +comptime-default-error-buffer-bytes+))
  "Evaluate the Rust demand calculator for BRIDGE-ID. Returns `(values min-bytes align)`."
  (ensure-comptime-library-loaded)
  (cffi:with-foreign-object (out-pair :uint64 2)
    (with-foreign-out-buffer (err-ptr err-cap error-buffer-bytes)
      (let ((rc (%comptime-query-demand bridge-id cap-ptr cap-len out-pair err-ptr err-cap)))
        (unless (zerop rc)
          (error 'mandrill-budget-compile-error
                 :diagnostic (if (> rc 0)
                                 (read-foreign-utf8-string err-ptr rc)
                                 (format nil "demand query failed for bridge_id ~D (rc=~D)" bridge-id rc))))
        (values (cffi:mem-aref out-pair :uint64 0)
                (cffi:mem-aref out-pair :uint64 1))))))

(defmacro define-demand-query (fn-name bridge-const struct-name doc (&rest fields) &key pads)
  (let ((cap (gensym "CAP")))
    `(defun ,fn-name (&key ,@(loop for f in fields collect (if (consp f) (list (first f) nil) (list f 0)))
                           (error-buffer-bytes +comptime-default-error-buffer-bytes+))
       ,doc
       (cffi:with-foreign-object (,cap '(:struct ,struct-name))
         (set-foreign-slots! ,cap ,struct-name
           ,@(loop for f in fields
                   collect (if (consp f) `(,(first f) (if ,(first f) 1 0)) `(,f ,f)))
           ,@(loop for p in pads unless (eq (first p) :zero-bytes) collect p))
         ,@(loop for p in pads
                 when (eq (first p) :zero-bytes)
                   collect (destructuring-bind (tag slot count) p
                             (declare (ignore tag))
                             (let ((pad-ptr (gensym "PAD")) (i (gensym "I")))
                               `(let ((,pad-ptr (cffi:foreign-slot-pointer ,cap '(:struct ,struct-name) ',slot)))
                                  (dotimes (,i ,count) (setf (cffi:mem-aref ,pad-ptr :uint8 ,i) 0))))))
         (query-bridge-demand ,bridge-const ,cap (cffi:foreign-type-size '(:struct ,struct-name))
                              :error-buffer-bytes error-buffer-bytes)))))

(define-demand-query query-tokio-demand +comptime-bridge-tokio+ comptime-tokio-demand-input
  "Compute exact regional `REGION_TOKIO` demand via `BRIDGE_TOKIO`."
  (tokio-workers task-admission blocking-admission timers))

(define-demand-query query-rayon-demand +comptime-bridge-rayon+ comptime-rayon-demand-input
  "Compute exact regional `REGION_RAYON` demand via `BRIDGE_RAYON`."
  (workers admission))

(define-demand-query query-html-demand +comptime-bridge-html+ comptime-html-demand-input
  "Compute exact regional `REGION_HTML` demand via `BRIDGE_HTML` (`HtmlRuntimeDemand`)."
  (max-concurrent-streams max-concurrent-suspense max-boundaries-per-suspense
   max-prefix-bytes max-suffix-bytes max-chunk-bytes max-sse-frame-bytes panic-message-bytes))

(define-demand-query query-cms-demand +comptime-bridge-cms+ comptime-cms-demand-input
  "Compute exact regional `REGION_CMS` demand via `BRIDGE_CMS` (`PreparedCmsMemory`)."
  (forms form-fields form-bytes validation-results validation-issues validation-bytes
   localized-drafts localized-draft-bytes event-frames event-frame-bytes))

(define-demand-query query-tracing-demand +comptime-bridge-tracing+ comptime-tracing-capacity
  "Compute exact regional `REGION_TRACING` demand via `BRIDGE_TRACING`."
  (spans name-bytes annotations annotation-bytes controls-frames
   diagnostic-entries diagnostic-message-bytes diagnostic-snapshots span-level)
  :pads ((pad0 0) (pad1 0) (pad2 0)))

(define-demand-query query-sql-demand +comptime-bridge-sql+ comptime-sql-capacities
  "Compute exact regional `REGION_SQL` demand via `BRIDGE_SQL`."
  (max-connections sessions frames-per-session row-lanes rows-per-lane
   max-columns-per-row bytes-per-row column-name-bytes column-type-bytes
   prepared-statements statement-sql-bytes statement-bindings statement-binding-bytes
   prepared-batches statements-per-batch result-outputs rows-per-output
   cleanup-buffers cleanup-retained-entries panic-slots panic-bytes-per-message recipe-frames))

(define-demand-query query-identity-demand +comptime-bridge-identity+ comptime-identity-capacities
  "Compute exact regional `REGION_IDENTITY` demand via `BRIDGE_IDENTITY`."
  (workflow-admission password-workers password-managers max-blocking-threads invocations
   security-records-per-invocation security-record-bytes record-operations record-bytes
   challenge-capacity scope-payload-bytes result-text-bytes grants-per-admitted-lane))

(define-demand-query query-web-demand +comptime-bridge-web+ comptime-web-capacities
  "Compute exact regional `REGION_WEB` demand via `BRIDGE_WEB`."
  (method-override-form-bytes method-override-form-fields prometheus-max-scrapes
   prometheus-output-bytes prometheus-collector-capacity prometheus-metric-name-bytes
   prometheus-body-frames prometheus-body-chunk-bytes prometheus-host-drain-timeout-ms
   prometheus-panic-message-bytes max-csp-header-bytes max-concurrent-requests
   diagnostics-concurrency sql-probe-concurrency (prometheus-enabled :bool)
   auth-max-in-flight auth-queue-limit)
  :pads ((reserved-flags 0) (:zero-bytes pad0 3)))

(define-demand-query query-otel-demand +comptime-bridge-otel+ comptime-otel-capacity
  "Compute exact regional `REGION_OTEL` demand via `BRIDGE_OTEL`."
  (spans name-bytes annotations annotation-bytes signal-records signal-record-bytes
   event-name-bytes signal-attributes signal-links metric-descriptors
   metric-series-per-descriptor metric-drafts metric-labels-per-series
   metric-label-bytes-per-series propagation-carriers propagation-fields
   propagation-values propagation-bytes export-batches export-bytes-per-batch
   controls-frames diagnostic-entries diagnostic-message-bytes diagnostic-snapshots
   lifecycle-additional-observers shutdown-workers shutdown-panic-bytes
   shutdown-worker-stack-bytes parker-slots run-frame-size blocking-queue-capacity
   blocking-workers context-slots))

(defun query-asgi-demand (&key (worker-threads 0) (max-blocking-threads 0)
                               (task-admission-limit 0) (blocking-admission-limit 0)
                               (prepared-timers 0) (install-os-signal-cancel nil)
                               (diag-entries 0) (diag-messages 0)
                               (diag-bytes-per-message 0) (diag-snapshots 0)
                               (max-connections 0) (max-concurrent-requests 0)
                               (max-queued-requests 0) (queue-wait-ms 0)
                               (body-frames-per-request 0) (max-body-chunk-bytes 0)
                               (native-byte-buffers 0) (native-bytes-per-buffer 0)
                               (max-response-header-fields 0) (max-response-header-bytes 0)
                               (max-ws-connections 0) (ws-max-message-bytes 0)
                               (ws-read-buffer-bytes 0) (ws-write-buffer-bytes 0)
                               (ws-max-write-buffer-bytes 0) (ws-max-frame-bytes 0)
                               (max-scope-extensions 0) (drain-timeout-ms 0)
                               (http1-header-timeout-ms 0) (idle-timeout-ms 0)
                               (protocols 0) (enable-websockets nil) (enable-lifespan nil)
                               (error-buffer-bytes +comptime-default-error-buffer-bytes+))
  "Compute exact regional `BRIDGE_ASGI` server/host demand."
  (cffi:with-foreign-object (cap '(:struct comptime-asgi-demand-input))
    (let ((tokio-ptr (cffi:foreign-slot-pointer cap '(:struct comptime-asgi-demand-input) 'tokio))
          (host-ptr  (cffi:foreign-slot-pointer cap '(:struct comptime-asgi-demand-input) 'host)))
      (set-foreign-slots! tokio-ptr comptime-tokio-config
        (worker-threads worker-threads) (max-blocking-threads max-blocking-threads)
        (task-admission-limit task-admission-limit) (blocking-admission-limit blocking-admission-limit)
        (prepared-timers prepared-timers) (install-os-signal-cancel (if install-os-signal-cancel 1 0))
        (diag-entries diag-entries) (diag-messages diag-messages)
        (diag-bytes-per-message diag-bytes-per-message) (diag-snapshots diag-snapshots))
      (let ((pad-ptr (cffi:foreign-slot-pointer tokio-ptr '(:struct comptime-tokio-config) 'pad)))
        (dotimes (i 3) (setf (cffi:mem-aref pad-ptr :uint8 i) 0)))
      (set-foreign-slots! host-ptr comptime-asgi-host-capacities
        (max-connections max-connections) (max-concurrent-requests max-concurrent-requests)
        (max-queued-requests max-queued-requests) (queue-wait-ms queue-wait-ms)
        (body-frames-per-request body-frames-per-request) (max-body-chunk-bytes max-body-chunk-bytes)
        (native-byte-buffers native-byte-buffers) (native-bytes-per-buffer native-bytes-per-buffer)
        (max-response-header-fields max-response-header-fields)
        (max-response-header-bytes max-response-header-bytes)
        (max-ws-connections max-ws-connections) (ws-max-message-bytes ws-max-message-bytes)
        (ws-read-buffer-bytes ws-read-buffer-bytes) (ws-write-buffer-bytes ws-write-buffer-bytes)
        (ws-max-write-buffer-bytes ws-max-write-buffer-bytes) (ws-max-frame-bytes ws-max-frame-bytes)
        (max-scope-extensions max-scope-extensions) (drain-timeout-ms drain-timeout-ms)
        (http1-header-timeout-ms http1-header-timeout-ms) (idle-timeout-ms idle-timeout-ms)
        (protocols protocols)
        (enable-websockets (if enable-websockets 1 0))
        (enable-lifespan (if enable-lifespan 1 0))
        (pad 0)))
    (query-bridge-demand +comptime-bridge-asgi+ cap
                         (cffi:foreign-type-size '(:struct comptime-asgi-demand-input))
                         :error-buffer-bytes error-buffer-bytes)))

;; 2. Turso Migration & `sqlx::Executor::describe()` Verification -----------

(defun %push-u8 (vec v) (vector-push-extend (logand v #xff) vec))
(defun %push-le (vec v bytes) (dotimes (i bytes) (%push-u8 vec (ash v (* -8 i)))))
(defun %push-octets (vec octets) (loop for b across octets do (%push-u8 vec b)))

(defun normalize-migration-spec (entry)
  (etypecase entry
    (sql-migration-spec entry)
    (list
     (let* ((version     (getf entry :version))
            (description (or (getf entry :description) ""))
            (up-sql      (or (getf entry :up-sql) (getf entry :up) ""))
            (down-sql    (or (getf entry :down-sql) (getf entry :down) ""))
            (reversible  (if (member :reversible entry)
                             (not (null (getf entry :reversible)))
                             (plusp (length down-sql))))
            (no-tx       (not (null (getf entry :no-tx)))))
       (unless (integerp version)
         (error 'mandrill-sql-compile-error
                :diagnostic (format nil "migration entry missing integer :version: ~S" entry)))
       (make-sql-migration-spec :version version :description description
                                :up-sql up-sql :down-sql down-sql
                                :reversible reversible :no-tx no-tx)))))

(defun build-turso-verify-frame (migrations query-sql expected-params
                                 verify-reversibility check-expected-params)
  (let* ((norm-migs (mapcar #'normalize-migration-spec migrations))
         (flags (logior (if verify-reversibility +comptime-turso-flag-verify-reversibility+ 0)
                        (if check-expected-params +comptime-turso-flag-check-expected-params+ 0)))
         (buf (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (%push-le buf flags 4)
    (%push-le buf expected-params 4)
    (%push-le buf (length norm-migs) 4)
    (dolist (mig norm-migs)
      (let ((desc-b (babel:string-to-octets (sql-migration-spec-description mig) :encoding :utf-8))
            (up-b   (babel:string-to-octets (sql-migration-spec-up-sql mig) :encoding :utf-8))
            (down-b (babel:string-to-octets (sql-migration-spec-down-sql mig) :encoding :utf-8)))
        (%push-le buf (sql-migration-spec-version mig) 8)
        (%push-u8 buf (if (sql-migration-spec-reversible mig) 1 0))
        (%push-u8 buf (if (sql-migration-spec-no-tx mig) 1 0))
        (%push-le buf 0 2)
        (%push-le buf (length desc-b) 4)
        (%push-le buf (length up-b) 4)
        (%push-le buf (length down-b) 4)
        (%push-octets buf desc-b)
        (%push-octets buf up-b)
        (%push-octets buf down-b)))
    (if (and query-sql (plusp (length query-sql)))
        (let ((q-b (babel:string-to-octets query-sql :encoding :utf-8)))
          (%push-le buf (length q-b) 4)
          (%push-octets buf q-b))
        (%push-le buf 0 4))
    buf))

(defun verify-turso-migrations-and-query
    (migrations &key query-sql
                     (expected-params 0 expected-params-p)
                     (verify-reversibility t)
                     (check-expected-params expected-params-p)
                     (error-buffer-bytes +comptime-default-error-buffer-bytes+))
  "Verify migrations and optional QUERY-SQL against live `:memory:` Turso.
Returns `(values param-count col-count non-null-mask-lo)`."
  (ensure-comptime-library-loaded)
  (let ((frame (build-turso-verify-frame migrations query-sql expected-params
                                         verify-reversibility check-expected-params)))
    (with-octets-foreign-slice (req-ptr req-len frame)
      (cffi:with-foreign-object (meta :uint64 3)
        (with-foreign-out-buffer (err-ptr err-cap error-buffer-bytes)
          (let ((rc (%comptime-turso-verify req-ptr req-len meta 3 err-ptr err-cap)))
            (unless (zerop rc)
              (error 'mandrill-sql-compile-error
                     :diagnostic (if (> rc 0)
                                     (read-foreign-utf8-string err-ptr rc)
                                     (format nil "Turso verification failed (rc=~D)" rc))))
            (values (cffi:mem-aref meta :uint64 0)
                    (cffi:mem-aref meta :uint64 1)
                    (cffi:mem-aref meta :uint64 2))))))))

;; 3. Compile-Time Vite Manifest Resolution & Asset Enumeration -------------

(defun vite-error-message (code context)
  (case code
    (-1 (format nil "VITE_ERR_MISSING_FILE: missing directory, manifest.json, or asset (~A)" context))
    (-2 (format nil "VITE_ERR_BAD_JSON: malformed manifest JSON, symlink, or unsafe path (~A)" context))
    (-3 (format nil "VITE_ERR_MISSING_KEY: unknown logical key or asset index (~A)" context))
    (-4 (format nil "VITE_ERR_BUFFER_TOO_SMALL: output buffer smaller than asset (~A)" context))
    (-5 (format nil "VITE_ERR_INVALID_ARGS: invalid arguments (~A)" context))
    (otherwise (format nil "unexpected Vite comptime error code ~D (~A)" code context))))

(defun %vite-check-rc (rc context)
  (when (< rc 0)
    (error 'mandrill-vite-compile-error :error-code rc :diagnostic (vite-error-message rc context)))
  rc)

(defun vite-resolve-url (static-dir logical-key)
  (ensure-comptime-library-loaded)
  (let ((ctx (format nil "~A / ~A" static-dir logical-key)))
    (with-foreign-slices ((dir-ptr dir-len static-dir)
                          (key-ptr key-len logical-key))
      (let ((needed (%vite-check-rc
                     (%comptime-vite-resolve-url dir-ptr dir-len key-ptr key-len (cffi:null-pointer) 0)
                     ctx)))
        (if (zerop needed)
            ""
            (with-foreign-out-buffer (out-ptr out-cap needed)
              (read-foreign-utf8-string
               out-ptr
               (%vite-check-rc
                (%comptime-vite-resolve-url dir-ptr dir-len key-ptr key-len out-ptr out-cap)
                ctx))))))))

(defun vite-read-asset (static-dir index kind)
  "Query static asset metadata or bytes from STATIC-DIR for INDEX and KIND (`+comptime-vite-kind-*+`)."
  (ensure-comptime-library-loaded)
  (with-utf8-foreign-slice (dir-ptr dir-len static-dir)
    (let ((ctx (format nil "~A [index=~D kind=~D]" static-dir index kind)))
      (case kind
        ((#.+comptime-vite-kind-count+
          #.+comptime-vite-kind-is-immutable+
          #.+comptime-vite-kind-total-raw-bytes+
          #.+comptime-vite-kind-total-url-bytes+
          #.+comptime-vite-kind-total-mime-bytes+)
         (%vite-check-rc
          (%comptime-vite-read-asset dir-ptr dir-len index kind (cffi:null-pointer) 0) ctx))
        ((#.+comptime-vite-kind-url-path+
          #.+comptime-vite-kind-content-type+
          #.+comptime-vite-kind-etag+
          #.+comptime-vite-kind-raw-bytes+)
         (let ((needed (%vite-check-rc
                        (%comptime-vite-read-asset dir-ptr dir-len index kind (cffi:null-pointer) 0) ctx))
               (raw-p (= kind +comptime-vite-kind-raw-bytes+)))
           (if (zerop needed)
               (if raw-p (make-array 0 :element-type '(unsigned-byte 8)) "")
               (with-foreign-out-buffer (out-ptr out-cap needed)
                 (let ((written (%vite-check-rc
                                 (%comptime-vite-read-asset dir-ptr dir-len index kind out-ptr out-cap) ctx)))
                   (if raw-p
                       (read-foreign-octets out-ptr written)
                       (read-foreign-utf8-string out-ptr written)))))))
        (otherwise (%vite-check-rc +comptime-vite-err-invalid-args+ ctx))))))

;; 4. Authoritative Compile-Time Validators & Resolvers ---------------------

(defun %comptime-read-diagnostic (err-ptr err-len-ptr status context)
  (let ((written (cffi:mem-ref err-len-ptr 'mandrill-usize)))
    (if (plusp written)
        (read-foreign-utf8-string err-ptr written)
        (format nil "~A failed with comptime status ~D" context status))))

(defun %comptime-split-lines (str)
  (when (and str (plusp (length str)))
    (loop with start = 0
          with len = (length str)
          for nl = (position #\Newline str :start start)
          collect (subseq str start (or nl len))
          while nl
          do (setf start (1+ nl)))))

(defun %comptime-vite-error-code (status)
  (case status
    (#.+comptime-err-not-found+        +comptime-vite-err-missing-file+)
    (#.+comptime-err-bad-manifest+     +comptime-vite-err-bad-json+)
    (#.+comptime-err-missing-key+      +comptime-vite-err-missing-key+)
    (#.+comptime-err-buffer-too-small+ +comptime-vite-err-buffer-too-small+)
    (#.+comptime-err-invalid-arg+      +comptime-vite-err-invalid-args+)
    (otherwise status)))

(defun %comptime-vite-error-tag (status)
  (case status
    (#.+comptime-err-not-found+        "VITE_ERR_MISSING_FILE")
    (#.+comptime-err-bad-manifest+     "VITE_ERR_BAD_JSON")
    (#.+comptime-err-missing-key+      "VITE_ERR_MISSING_KEY")
    (#.+comptime-err-buffer-too-small+ "VITE_ERR_BUFFER_TOO_SMALL")
    (#.+comptime-err-invalid-arg+      "VITE_ERR_INVALID_ARGS")
    (otherwise nil)))

(defun %signal-vite-full-url-error (status err-ptr err-len-ptr context)
  (let* ((raw-diag (%comptime-read-diagnostic err-ptr err-len-ptr status context))
         (tag (%comptime-vite-error-tag status))
         (diag (if tag (format nil "~A: ~A" tag raw-diag) raw-diag)))
    (error 'mandrill-vite-compile-error
           :error-code (%comptime-vite-error-code status)
           :diagnostic diag)))

(defun vite-resolve-full-url (static-dir url-prefix logical-key
                              &key (error-buffer-bytes +comptime-default-error-buffer-bytes+))
  "Verify `<STATIC-DIR>/manifest.json`, resolve LOGICAL-KEY, and join URL-PREFIX + relative asset path.
Uses two-phase sizing and raises `mandrill-vite-compile-error` with exact Vite error-code mapping on failure."
  (ensure-comptime-library-loaded)
  (let ((ctx (format nil "vite-resolve-full-url (~A / ~A / ~A)" static-dir url-prefix logical-key)))
    (with-foreign-slices ((dir-ptr dir-len (or static-dir ""))
                          (pfx-ptr pfx-len (or url-prefix ""))
                          (key-ptr key-len (or logical-key "")))
      (cffi:with-foreign-objects ((out-len 'mandrill-usize) (err-len 'mandrill-usize))
        (with-foreign-out-buffer (err-ptr err-cap error-buffer-bytes)
          (setf (cffi:mem-ref out-len 'mandrill-usize) 0
                (cffi:mem-ref err-len 'mandrill-usize) 0)
          (let ((st (%comptime-vite-resolve-full-url
                     dir-ptr dir-len pfx-ptr pfx-len key-ptr key-len
                     (cffi:null-pointer) 0 out-len err-ptr err-cap err-len)))
            (cond
              ((= st +comptime-ok+) "")
              ((= st +comptime-err-buffer-too-small+)
               (let ((needed (cffi:mem-ref out-len 'mandrill-usize)))
                 (setf (cffi:mem-ref out-len 'mandrill-usize) 0
                       (cffi:mem-ref err-len 'mandrill-usize) 0)
                 (with-foreign-out-buffer (out-ptr out-cap needed)
                   (let ((st2 (%comptime-vite-resolve-full-url
                               dir-ptr dir-len pfx-ptr pfx-len key-ptr key-len
                               out-ptr out-cap out-len err-ptr err-cap err-len)))
                     (if (= st2 +comptime-ok+)
                         (read-foreign-utf8-string out-ptr (cffi:mem-ref out-len 'mandrill-usize))
                         (%signal-vite-full-url-error st2 err-ptr err-len ctx))))))
              (t (%signal-vite-full-url-error st err-ptr err-len ctx)))))))))

(defun comptime-parse-route-pattern (prefix pattern
                                     &key (error-buffer-bytes +comptime-default-error-buffer-bytes+))
  "Join PREFIX + PATTERN, validate against `compile_route_pattern` rules with two-phase sizing,
and return `(values normalized-sig params-list flags)`. Signals `mandrill-compile-error` on failure."
  (ensure-comptime-library-loaded)
  (with-foreign-slices ((pfx-ptr pfx-len (or prefix ""))
                        (pat-ptr pat-len (or pattern "")))
    (cffi:with-foreign-objects ((sig-len 'mandrill-usize)
                                (par-len 'mandrill-usize)
                                (out-flags :uint32)
                                (err-len 'mandrill-usize))
      (with-foreign-out-buffer (err-ptr err-cap error-buffer-bytes)
        (setf (cffi:mem-ref sig-len 'mandrill-usize) 0
              (cffi:mem-ref par-len 'mandrill-usize) 0
              (cffi:mem-ref out-flags :uint32) 0
              (cffi:mem-ref err-len 'mandrill-usize) 0)
        (let ((st (%comptime-parse-route-pattern
                   pfx-ptr pfx-len pat-ptr pat-len
                   (cffi:null-pointer) 0 sig-len
                   (cffi:null-pointer) 0 par-len
                   out-flags err-ptr err-cap err-len)))
          (cond
            ((= st +comptime-ok+)
             (values "" nil (cffi:mem-ref out-flags :uint32)))
            ((= st +comptime-err-buffer-too-small+)
             (let ((need-sig (cffi:mem-ref sig-len 'mandrill-usize))
                   (need-par (cffi:mem-ref par-len 'mandrill-usize)))
               (setf (cffi:mem-ref sig-len 'mandrill-usize) 0
                     (cffi:mem-ref par-len 'mandrill-usize) 0
                     (cffi:mem-ref out-flags :uint32) 0
                     (cffi:mem-ref err-len 'mandrill-usize) 0)
               (with-foreign-out-buffer (sig-ptr sig-cap need-sig)
                 (with-foreign-out-buffer (par-ptr par-cap need-par)
                   (let ((st2 (%comptime-parse-route-pattern
                               pfx-ptr pfx-len pat-ptr pat-len
                               sig-ptr sig-cap sig-len
                               par-ptr par-cap par-len
                               out-flags err-ptr err-cap err-len)))
                     (unless (= st2 +comptime-ok+)
                       (error 'mandrill-compile-error
                              :diagnostic (%comptime-read-diagnostic err-ptr err-len st2 "parse-route-pattern")))
                     (values (read-foreign-utf8-string sig-ptr (cffi:mem-ref sig-len 'mandrill-usize))
                             (%comptime-split-lines
                              (read-foreign-utf8-string par-ptr (cffi:mem-ref par-len 'mandrill-usize)))
                             (cffi:mem-ref out-flags :uint32)))))))
            (t
             (error 'mandrill-compile-error
                    :diagnostic (%comptime-read-diagnostic err-ptr err-len st "parse-route-pattern")))))))))

(defun comptime-validate-pipeline-stage (phase-code name &optional (key "") (value ""))
  "Validate a Layer-1 `Pipeline` stage phase, canonical name, and key/value constraints.
Returns `T` on `+comptime-ok+`, else `(values NIL status diagnostic)`."
  (ensure-comptime-library-loaded)
  (with-foreign-slices ((n-ptr n-len (or name ""))
                        (k-ptr k-len (or key ""))
                        (v-ptr v-len (or value "")))
    (cffi:with-foreign-object (err-len 'mandrill-usize)
      (setf (cffi:mem-ref err-len 'mandrill-usize) 0)
      (with-foreign-out-buffer (err-ptr err-cap +comptime-default-error-buffer-bytes+)
        (let ((st (%comptime-validate-pipeline-stage
                   phase-code n-ptr n-len k-ptr k-len v-ptr v-len err-ptr err-cap err-len)))
          (if (= st +comptime-ok+)
              t
              (values nil st (%comptime-read-diagnostic err-ptr err-len st "validate-pipeline-stage"))))))))

(defun comptime-canonicalize-bcp47 (raw &key (error-buffer-bytes +comptime-default-error-buffer-bytes+))
  "Validate and canonicalize an RFC 5646 / BCP-47 language tag via Rust `CultureId`.
Returns `(values canonical-str status diagnostic)`."
  (ensure-comptime-library-loaded)
  (with-utf8-foreign-slice (r-ptr r-len (or raw ""))
    (cffi:with-foreign-objects ((out-len 'mandrill-usize) (err-len 'mandrill-usize))
      (with-foreign-out-buffer (err-ptr err-cap error-buffer-bytes)
        (setf (cffi:mem-ref out-len 'mandrill-usize) 0
              (cffi:mem-ref err-len 'mandrill-usize) 0)
        (let ((st (%comptime-canonicalize-bcp47
                   r-ptr r-len (cffi:null-pointer) 0 out-len err-ptr err-cap err-len)))
          (cond
            ((= st +comptime-ok+)
             (values "" +comptime-ok+ nil))
            ((= st +comptime-err-buffer-too-small+)
             (let ((needed (cffi:mem-ref out-len 'mandrill-usize)))
               (setf (cffi:mem-ref out-len 'mandrill-usize) 0
                     (cffi:mem-ref err-len 'mandrill-usize) 0)
               (with-foreign-out-buffer (out-ptr out-cap needed)
                 (let ((st2 (%comptime-canonicalize-bcp47
                             r-ptr r-len out-ptr out-cap out-len err-ptr err-cap err-len)))
                   (if (= st2 +comptime-ok+)
                       (values (read-foreign-utf8-string out-ptr (cffi:mem-ref out-len 'mandrill-usize))
                               +comptime-ok+ nil)
                       (values nil st2 (%comptime-read-diagnostic err-ptr err-len st2 "canonicalize-bcp47")))))))
            (t
             (values nil st (%comptime-read-diagnostic err-ptr err-len st "canonicalize-bcp47")))))))))

(defun comptime-validate-html-ident (kind ident
                                     &key (error-buffer-bytes +comptime-default-error-buffer-bytes+))
  "Validate an HTML5/SVG/Datastar tag (`+comptime-html-ident-tag+` or `:tag`) or attribute
(`+comptime-html-ident-attr+` or `:attr`) identifier via `effect_html::security`.
Returns `(values ok-p is-void-p diagnostic)`."
  (ensure-comptime-library-loaded)
  (let ((kind-code (case kind
                     (:tag  +comptime-html-ident-tag+)
                     (:attr +comptime-html-ident-attr+)
                     (otherwise kind))))
    (with-utf8-foreign-slice (id-ptr id-len (or ident ""))
      (cffi:with-foreign-objects ((out-void :uint8) (err-len 'mandrill-usize))
        (setf (cffi:mem-ref out-void :uint8) 0
              (cffi:mem-ref err-len 'mandrill-usize) 0)
        (with-foreign-out-buffer (err-ptr err-cap error-buffer-bytes)
          (let ((st (%comptime-validate-html-ident
                     kind-code id-ptr id-len out-void err-ptr err-cap err-len)))
            (if (= st +comptime-ok+)
                (values t (not (zerop (cffi:mem-ref out-void :uint8))) nil)
                (values nil nil (%comptime-read-diagnostic err-ptr err-len st "validate-html-ident")))))))))

(defun comptime-parse-json-tlv (json-string max-depth
                                &key (error-buffer-bytes +comptime-default-error-buffer-bytes+))
  "Parse RFC 8259 JSON-STRING at compile time via host `libmandrill_comptime_v1` into compact TLV octets.
Returns `(values octets status diagnostic)`."
  (ensure-comptime-library-loaded)
  (with-utf8-foreign-slice (j-ptr j-len (or json-string ""))
    (cffi:with-foreign-objects ((out-len 'mandrill-usize) (err-len 'mandrill-usize))
      (with-foreign-out-buffer (err-ptr err-cap error-buffer-bytes)
        (setf (cffi:mem-ref out-len 'mandrill-usize) 0
              (cffi:mem-ref err-len 'mandrill-usize) 0)
        (let ((st (%comptime-parse-json-tlv
                   j-ptr j-len max-depth (cffi:null-pointer) 0 out-len err-ptr err-cap err-len)))
          (cond
            ((= st +comptime-ok+)
             (values (make-array 0 :element-type '(unsigned-byte 8)) +comptime-ok+ nil))
            ((= st +comptime-err-buffer-too-small+)
             (let ((needed (cffi:mem-ref out-len 'mandrill-usize)))
               (setf (cffi:mem-ref out-len 'mandrill-usize) 0
                     (cffi:mem-ref err-len 'mandrill-usize) 0)
               (with-foreign-out-buffer (out-ptr out-cap needed)
                 (let ((st2 (%comptime-parse-json-tlv
                             j-ptr j-len max-depth out-ptr out-cap out-len err-ptr err-cap err-len)))
                   (if (= st2 +comptime-ok+)
                       (values (read-foreign-octets out-ptr (cffi:mem-ref out-len 'mandrill-usize))
                               +comptime-ok+ nil)
                       (values nil st2 (%comptime-read-diagnostic err-ptr err-len st2 "parse-json-tlv")))))))
            (t
             (values nil st (%comptime-read-diagnostic err-ptr err-len st "parse-json-tlv")))))))))
