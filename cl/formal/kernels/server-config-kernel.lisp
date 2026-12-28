;;;; cl/formal/kernels/server-config-kernel.lisp
;;;;
;;;; Domain 18: Guard-verified pure ANSI-CL `effect_server` configuration,
;;;; protocol/limit/timeout/capacity/WebSocket/SSE/Multipart validators,
;;;; RFC 9110 Section 13.2.2 `ResourceValidators` precondition precedence,
;;;; and `Representations` (`Vary` + `HEAD`) decision kernel.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `cl/formal/mandrill-formal-kernels.asd` with
;;;; ZERO ACL2 runtime packages loaded.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; ===========================================================================
;;; 1. Protocol & Numeric Constants (1:1 with `crates/effect_server`)
;;; ===========================================================================

(defun srv-http-proto-http1 ()
  "Wire/config tag for `HttpProtocols::Http1`."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun srv-http-proto-http2 ()
  "Wire/config tag for `HttpProtocols::Http2`."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun srv-http-proto-http1-and-2 ()
  "Wire/config tag for `HttpProtocols::Http1And2`."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun srv-http1-min-read-buffer-bytes ()
  "Minimum `PreparedHttp1Limits::read_buffer_bytes` (8192 bytes)."
  (declare (xargs :guard t :verify-guards t))
  8192)

(defun srv-http2-min-frame-bytes ()
  "Minimum RFC 9113 `PreparedHttp2Limits::max_frame_bytes` (16384 bytes)."
  (declare (xargs :guard t :verify-guards t))
  16384)

(defun srv-http2-max-frame-bytes ()
  "Maximum RFC 9113 `PreparedHttp2Limits::max_frame_bytes` (16777215 bytes)."
  (declare (xargs :guard t :verify-guards t))
  16777215)

(defun srv-i32-max ()
  "Maximum signed 32-bit integer (`i32::MAX = 2^31 - 1`) for HTTP/2 windows."
  (declare (xargs :guard t :verify-guards t))
  2147483647)

(defun srv-u32-max ()
  "Maximum unsigned 32-bit integer (`u32::MAX = 2^32 - 1`)."
  (declare (xargs :guard t :verify-guards t))
  4294967295)

(defun srv-u64-max ()
  "Maximum unsigned 64-bit integer (`u64::MAX = 2^64 - 1`)."
  (declare (xargs :guard t :verify-guards t))
  18446744073709551615)

(defun srv-min-request-snapshots-per-request ()
  "Minimum builtin metadata snapshots required per active request storage slot (4)."
  (declare (xargs :guard t :verify-guards t))
  4)

(defun srv-ws-close-message-too-big ()
  "RFC 6455 close status code `1009` (Message Too Big)."
  (declare (xargs :guard t :verify-guards t))
  1009)

;;; Internal width & byte-list predicates

(defun srv-u32-p (x)
  (declare (xargs :guard t :verify-guards t))
  (and (natp x) (<= x (srv-u32-max))))

(defun srv-u64-p (x)
  (declare (xargs :guard t :verify-guards t))
  (and (natp x) (<= x (srv-u64-max))))

(defun srv-pos-u64-p (x)
  (declare (xargs :guard t :verify-guards t))
  (and (posp x) (<= x (srv-u64-max))))

(defun srv-opt-u64-p (x)
  (declare (xargs :guard t :verify-guards t))
  (or (null x) (srv-u64-p x)))

(defun srv-byte-p (b)
  (declare (xargs :guard t :verify-guards t))
  (and (natp b) (<= b 255)))

;;; ===========================================================================
;;; 2. HTTP Status Validators (`BodyStatus`, `ProblemStatus`, `RedirectStatus`)
;;; ===========================================================================

(defun body-status-valid-p (code)
  "T iff `code` is a valid `BodyStatus` matching `crates/effect_server/src/validators.rs::BodyStatus::new`
and `http::StatusCode::from_u16`: integer in `200..=999` excluding `204`, `205`, `304`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (integerp code)
           (>= code 200)
           (<= code 999)
           (not (equal code 204))
           (not (equal code 205))
           (not (equal code 304)))
      t
    nil))

(defun validate-body-status (code)
  "Validate dynamic `BodyStatus` matching `crates/effect_server/src/validators.rs::BodyStatus::new`."
  (declare (xargs :guard t :verify-guards t))
  (if (body-status-valid-p code)
      (list :ok code)
    (list :err :invalid-body-status)))

(defun problem-status-valid-p (code)
  "T iff `code` is a valid `ProblemStatus`: HTTP 4xx/5xx (`400..=599`)."
  (declare (xargs :guard t :verify-guards t))
  (if (and (integerp code)
           (>= code 400)
           (<= code 599))
      t
    nil))

(defun validate-problem-status (code)
  "Validate `ProblemStatus` matching `crates/effect_server/src/reply.rs::ProblemStatus::new`."
  (declare (xargs :guard t :verify-guards t))
  (if (problem-status-valid-p code)
      (list :ok code)
    (list :err :invalid-problem-status)))

(defun redirect-status-valid-p (code)
  "T iff `code` is one of the exact supported `RedirectStatus` codes `{301, 302, 303, 307, 308}`."
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal code '(301 302 303 307 308))
      t
    nil))

(defun validate-redirect-status (code)
  "Validate `RedirectStatus` matching `crates/effect_server/src/reply.rs::RedirectStatus::new`."
  (declare (xargs :guard t :verify-guards t))
  (if (redirect-status-valid-p code)
      (list :ok code)
    (list :err :invalid-redirect-status)))

;;; ===========================================================================
;;; 3. Protocol, HTTP/1 & HTTP/2 Limits, Reset Limits, and Timeouts Validators
;;; ===========================================================================

(defun http-protocols-valid-p (protocols)
  "T iff `protocols` is `0` (Http1), `1` (Http2), or `2` (Http1And2)."
  (declare (xargs :guard t :verify-guards t))
  (if (or (equal protocols (srv-http-proto-http1))
          (equal protocols (srv-http-proto-http2))
          (equal protocols (srv-http-proto-http1-and-2)))
      t
    nil))

(defun validate-http1-limits (protocols has-http1-limits-p max-headers read-buffer-bytes)
  "Validate `PreparedHttp1Limits` against selected `HttpProtocols`:
- Forbidden when `protocols == 1` (`Http2`).
- Requires `max-headers >= 0` (u64) and `read-buffer-bytes >= 8192` (u64)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (http-protocols-valid-p protocols))
     (list :err :invalid-protocols))
    ((not (booleanp has-http1-limits-p))
     (list :err :invalid-arg))
    ((not has-http1-limits-p)
     (list :ok :disabled))
    ((equal protocols (srv-http-proto-http2))
     (list :err :http1-limits-require-http1))
    ((not (srv-u64-p max-headers))
     (list :err :invalid-max-headers))
    ((not (srv-u64-p read-buffer-bytes))
     (list :err :invalid-read-buffer-bytes))
    ((< read-buffer-bytes (srv-http1-min-read-buffer-bytes))
     (list :err :http1-read-buffer-too-small))
    (t
     (list :ok (list max-headers read-buffer-bytes)))))

(defun validate-http1-header-timeout (protocols has-timeout-p timeout-ms)
  "Validate `http1_header_timeout`: forbidden when `protocols == 1` (`Http2`)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (http-protocols-valid-p protocols))
     (list :err :invalid-protocols))
    ((not (booleanp has-timeout-p))
     (list :err :invalid-arg))
    ((not has-timeout-p)
     (list :ok :disabled))
    ((equal protocols (srv-http-proto-http2))
     (list :err :http1-header-timeout-requires-http1))
    ((not (srv-u64-p timeout-ms))
     (list :err :invalid-http1-header-timeout))
    (t
     (list :ok timeout-ms))))

(defun validate-http2-limits
    (protocols has-http2-limits-p
     max-header-list-bytes max-frame-bytes
     stream-window-bytes connection-window-bytes max-send-buffer-bytes)
  "Validate `PreparedHttp2Limits` against selected `HttpProtocols`:
- Forbidden when `protocols == 0` (`Http1`).
- `max-header-list-bytes`: `u32`
- `16384 <= max-frame-bytes <= 16777215`
- `0 <= stream-window-bytes <= 2147483647` (`i32::MAX`)
- `0 <= connection-window-bytes <= 2147483647` (`i32::MAX`)
- `0 <= max-send-buffer-bytes <= 4294967295` (`u32::MAX`)"
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (http-protocols-valid-p protocols))
     (list :err :invalid-protocols))
    ((not (booleanp has-http2-limits-p))
     (list :err :invalid-arg))
    ((not has-http2-limits-p)
     (list :ok :disabled))
    ((equal protocols (srv-http-proto-http1))
     (list :err :http2-limits-require-http2))
    ((not (srv-u32-p max-header-list-bytes))
     (list :err :invalid-max-header-list-bytes))
    ((not (and (natp max-frame-bytes)
               (>= max-frame-bytes (srv-http2-min-frame-bytes))
               (<= max-frame-bytes (srv-http2-max-frame-bytes))))
     (list :err :http2-max-frame-out-of-range))
    ((not (and (natp stream-window-bytes)
               (<= stream-window-bytes (srv-i32-max))))
     (list :err :http2-stream-window-out-of-range))
    ((not (and (natp connection-window-bytes)
               (<= connection-window-bytes (srv-i32-max))))
     (list :err :http2-connection-window-out-of-range))
    ((not (srv-u32-p max-send-buffer-bytes))
     (list :err :http2-max-send-buffer-out-of-range))
    (t
     (list :ok (list max-header-list-bytes max-frame-bytes
                     stream-window-bytes connection-window-bytes
                     max-send-buffer-bytes)))))

(defun validate-http2-reset-limits
    (protocols has-reset-limits-p pending-accept-resets local-error-resets)
  "Validate `PreparedHttp2ResetLimits`:
- Forbidden when `protocols == 0` (`Http1`).
- `pending-accept-resets >= 0`, `local-error-resets >= 0` (u64)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (http-protocols-valid-p protocols))
     (list :err :invalid-protocols))
    ((not (booleanp has-reset-limits-p))
     (list :err :invalid-arg))
    ((not has-reset-limits-p)
     (list :ok :disabled))
    ((equal protocols (srv-http-proto-http1))
     (list :err :http2-reset-limits-require-http2))
    ((not (srv-u64-p pending-accept-resets))
     (list :err :invalid-pending-accept-resets))
    ((not (srv-u64-p local-error-resets))
     (list :err :invalid-local-error-resets))
    (t
     (list :ok (list pending-accept-resets local-error-resets)))))

(defun validate-http-timeouts (first-head-ms idle-ms)
  "Validate `PreparedHttpTimeouts`: optional `first-head-ms` and `idle-ms` (`nil` or `0 <= ms <= u64::MAX`)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (srv-opt-u64-p first-head-ms))
     (list :err :invalid-first-head-timeout))
    ((not (srv-opt-u64-p idle-ms))
     (list :err :invalid-idle-timeout))
    (t
     (list :ok (list first-head-ms idle-ms)))))

;;; ===========================================================================
;;; 4. `BodyPolicy`, `PreparedHostCapacity`, `PreparedRequestQueue`, `StaticOverloadReply`
;;; ===========================================================================

(defun validate-body-policy (frames chunk-bytes)
  "Validate `BodyPolicy`: `frames >= 1` and `chunk-bytes >= 1` (both within u64)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (srv-pos-u64-p frames))
     (list :err :invalid-body-frames))
    ((not (srv-pos-u64-p chunk-bytes))
     (list :err :invalid-body-chunk-bytes))
    (t
     (list :ok (list frames chunk-bytes)))))

(defun validate-prepared-host-capacity
    (protocols connections requests-per-connection children-per-connection
     terminal-origins request-storage-requests request-storage-snapshots)
  "Validate `PreparedHostCapacity` & request-storage floors:
- `connections * requests-per-connection <= u64::MAX`
- HTTP/2 (`protocols` in `{1, 2}`) requires `requests-per-connection <= 4294967295` (`u32::MAX`)
- When `connections > 0 && requests-per-connection > 0 && terminal-origins > 0`,
  requires `request-storage-requests >= 1` and
  `request-storage-snapshots >= 4 * request-storage-requests`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (http-protocols-valid-p protocols))
     (list :err :invalid-protocols))
    ((not (srv-u64-p connections))
     (list :err :invalid-connections))
    ((not (srv-u64-p requests-per-connection))
     (list :err :invalid-requests-per-connection))
    ((not (srv-u64-p children-per-connection))
     (list :err :invalid-children-per-connection))
    ((not (srv-u64-p terminal-origins))
     (list :err :invalid-terminal-origins))
    ((not (srv-u64-p request-storage-requests))
     (list :err :invalid-request-storage-requests))
    ((not (srv-u64-p request-storage-snapshots))
     (list :err :invalid-request-storage-snapshots))
    ((> (* connections requests-per-connection) (srv-u64-max))
     (list :err :request-slots-overflow))
    ((and (or (equal protocols (srv-http-proto-http2))
              (equal protocols (srv-http-proto-http1-and-2)))
          (> requests-per-connection (srv-u32-max)))
     (list :err :http2-requests-per-connection-exceeds-u32))
    ((and (> connections 0)
          (> requests-per-connection 0)
          (> terminal-origins 0)
          (< request-storage-requests 1))
     (list :err :insufficient-request-storage-requests))
    ((and (> connections 0)
          (> requests-per-connection 0)
          (> terminal-origins 0)
          (< request-storage-snapshots
             (* (srv-min-request-snapshots-per-request)
                request-storage-requests)))
     (list :err :insufficient-request-storage-snapshots))
    (t
     (list :ok (list (* connections requests-per-connection)
                     request-storage-requests
                     request-storage-snapshots)))))

(defun validate-request-queue (enabled-p wait-ms)
  "Validate `PreparedRequestQueue`: when `enabled-p` is T, requires `wait-ms >= 1` (`!wait.is_zero()`)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (booleanp enabled-p))
     (list :err :invalid-arg))
    ((not enabled-p)
     (list :ok :disabled))
    ((not (srv-pos-u64-p wait-ms))
     (list :err :non-positive-queue-wait))
    (t
     (list :ok wait-ms))))

(defun validate-static-overload-reply (status-code)
  "Validate `StaticOverloadReply`: status must satisfy `body-status-valid-p`."
  (declare (xargs :guard t :verify-guards t))
  (if (body-status-valid-p status-code)
      (list :ok status-code)
    (list :err :invalid-overload-status)))

;;; ===========================================================================
;;; 5. `WebSocketOptions`, `SsePolicy`, & `MultipartPolicy` Validators
;;; ===========================================================================

(defun ws-subprotocol-byte-valid-p (b)
  "T iff byte `b` is visible ASCII `[32..=126]` or HTAB `9`, matching `websocket.rs`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (natp b)
           (or (equal b 9)
               (and (>= b 32) (<= b 126))))
      t
    nil))

(defun srv-ws-subprotocol-bytes-scan (bytes)
  (declare (xargs :guard t :verify-guards t))
  (if (atom bytes)
      (null bytes)
    (and (ws-subprotocol-byte-valid-p (car bytes))
         (srv-ws-subprotocol-bytes-scan (cdr bytes)))))

(defun ws-subprotocol-bytes-valid-p (bytes)
  "T iff `bytes` is a non-empty proper list of valid subprotocol header bytes."
  (declare (xargs :guard t :verify-guards t))
  (and (consp bytes)
       (srv-ws-subprotocol-bytes-scan bytes)))

(defun ws-subprotocol-list-valid-p (subprotocols)
  "T iff `subprotocols` is a proper list where every element satisfies `ws-subprotocol-bytes-valid-p`."
  (declare (xargs :guard t :verify-guards t))
  (if (atom subprotocols)
      (null subprotocols)
    (and (ws-subprotocol-bytes-valid-p (car subprotocols))
         (ws-subprotocol-list-valid-p (cdr subprotocols)))))

(defun validate-websocket-options
    (read-buffer-bytes write-buffer-bytes max-write-buffer-bytes
     max-frame-bytes max-message-bytes receive-buffer-bytes subprotocols)
  "Validate `WebSocketOptions` matching `crates/effect_server/src/websocket.rs::WebSocketPolicy::new`:
- All 6 numeric bounds strictly positive (`>= 1`, within u64)
- Strict `max-write-buffer-bytes > write-buffer-bytes`
- Every subprotocol byte list is non-empty and contains only visible ASCII `[32..=126]` or `9`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (srv-pos-u64-p read-buffer-bytes))
     (list :err :invalid-ws-read-buffer))
    ((not (srv-pos-u64-p write-buffer-bytes))
     (list :err :invalid-ws-write-buffer))
    ((not (srv-pos-u64-p max-write-buffer-bytes))
     (list :err :invalid-ws-max-write-buffer))
    ((<= max-write-buffer-bytes write-buffer-bytes)
     (list :err :ws-max-write-not-gt-write))
    ((not (srv-pos-u64-p max-frame-bytes))
     (list :err :invalid-ws-max-frame))
    ((not (srv-pos-u64-p max-message-bytes))
     (list :err :invalid-ws-max-message))
    ((not (srv-pos-u64-p receive-buffer-bytes))
     (list :err :invalid-ws-receive-buffer))
    ((not (ws-subprotocol-list-valid-p subprotocols))
     (list :err :invalid-ws-subprotocols))
    (t
     (list :ok (list read-buffer-bytes write-buffer-bytes max-write-buffer-bytes
                     max-frame-bytes max-message-bytes receive-buffer-bytes)))))

(defun validate-sse-policy (frame-bytes cursor-bytes)
  "Validate `SsePolicy`: `frame-bytes >= 1` and `cursor-bytes >= 1` (within u64)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (srv-pos-u64-p frame-bytes))
     (list :err :invalid-sse-frame-bytes))
    ((not (srv-pos-u64-p cursor-bytes))
     (list :err :invalid-sse-cursor-bytes))
    (t
     (list :ok (list frame-bytes cursor-bytes)))))

(defun sse-event-name-valid-p (bytes)
  "T iff `bytes` is a proper byte list containing neither CR (13) nor LF (10)."
  (declare (xargs :guard t :verify-guards t))
  (if (atom bytes)
      (null bytes)
    (let ((b (car bytes)))
      (and (srv-byte-p b)
           (not (equal b 13))
           (not (equal b 10))
           (sse-event-name-valid-p (cdr bytes))))))

(defun srv-sse-id-bytes-clean-p (bytes)
  (declare (xargs :guard t :verify-guards t))
  (if (atom bytes)
      (null bytes)
    (let ((b (car bytes)))
      (and (srv-byte-p b)
           (not (equal b 0))
           (not (equal b 13))
           (not (equal b 10))
           (srv-sse-id-bytes-clean-p (cdr bytes))))))

(defun sse-id-valid-p (bytes cursor-bytes)
  "T iff `bytes` is a proper byte list containing no NUL (0), CR (13), or LF (10),
and `(len bytes) <= cursor-bytes` with `cursor-bytes >= 1`."
  (declare (xargs :guard t :verify-guards t))
  (and (srv-pos-u64-p cursor-bytes)
       (srv-sse-id-bytes-clean-p bytes)
       (<= (len bytes) cursor-bytes)))

(defun validate-multipart-policy
    (body-bytes part-bytes header-bytes max-headers parts field-bytes memory-bytes)
  "Validate `MultipartPolicy`: all 7 resource bounds strictly positive (`>= 1`, within u64)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (srv-pos-u64-p body-bytes))   (list :err :invalid-multipart-body))
    ((not (srv-pos-u64-p part-bytes))   (list :err :invalid-multipart-part-bytes))
    ((not (srv-pos-u64-p header-bytes)) (list :err :invalid-multipart-header-bytes))
    ((not (srv-pos-u64-p max-headers))  (list :err :invalid-multipart-max-headers))
    ((not (srv-pos-u64-p parts))        (list :err :invalid-multipart-parts))
    ((not (srv-pos-u64-p field-bytes))  (list :err :invalid-multipart-field-bytes))
    ((not (srv-pos-u64-p memory-bytes)) (list :err :invalid-multipart-memory-bytes))
    (t
     (list :ok (list body-bytes part-bytes header-bytes max-headers
                     parts field-bytes memory-bytes)))))

;;; ===========================================================================
;;; 6. Combined `PreparedServer` Configuration Validator
;;; ===========================================================================

(defun validate-prepared-server-config
    (protocols
     has-http1-limits-p http1-max-headers http1-read-buffer-bytes
     has-http1-header-timeout-p http1-header-timeout-ms
     has-http2-limits-p h2-max-header-list h2-max-frame h2-stream-win h2-conn-win h2-max-send
     has-http2-reset-limits-p h2-pending-resets h2-local-resets
     first-head-timeout-ms idle-timeout-ms
     body-frames body-chunk-bytes
     connections requests-per-connection children-per-connection
     terminal-origins req-storage-reqs req-storage-snaps
     queue-enabled-p queue-wait-ms
     overload-status)
  "End-to-end configuration gate composing every `PreparedServer` sub-validator.
Returns `(:ok :valid)` iff every component satisfies its exact `effect_server` invariant,
or the first failing `(:err reason)`."
  (declare (xargs :guard t :verify-guards t))
  (let ((r1 (validate-http1-limits protocols has-http1-limits-p
                                   http1-max-headers http1-read-buffer-bytes)))
    (if (not (eq (car r1) :ok))
        r1
      (let ((r2 (validate-http1-header-timeout protocols has-http1-header-timeout-p
                                               http1-header-timeout-ms)))
        (if (not (eq (car r2) :ok))
            r2
          (let ((r3 (validate-http2-limits protocols has-http2-limits-p
                                           h2-max-header-list h2-max-frame
                                           h2-stream-win h2-conn-win h2-max-send)))
            (if (not (eq (car r3) :ok))
                r3
              (let ((r4 (validate-http2-reset-limits protocols has-http2-reset-limits-p
                                                     h2-pending-resets h2-local-resets)))
                (if (not (eq (car r4) :ok))
                    r4
                  (let ((r5 (validate-http-timeouts first-head-timeout-ms idle-timeout-ms)))
                    (if (not (eq (car r5) :ok))
                        r5
                      (let ((r6 (validate-body-policy body-frames body-chunk-bytes)))
                        (if (not (eq (car r6) :ok))
                            r6
                          (let ((r7 (validate-prepared-host-capacity
                                     protocols connections requests-per-connection
                                     children-per-connection terminal-origins
                                     req-storage-reqs req-storage-snaps)))
                            (if (not (eq (car r7) :ok))
                                r7
                              (let ((r8 (validate-request-queue queue-enabled-p queue-wait-ms)))
                                (if (not (eq (car r8) :ok))
                                    r8
                                  (let ((r9 (validate-static-overload-reply overload-status)))
                                    (if (not (eq (car r9) :ok))
                                        r9
                                      (list :ok :valid))))))))))))))))))))

;;; ===========================================================================
;;; 7. RFC 9110 Section 13.2.2 `ResourceValidators` Precedence Kernel
;;; ===========================================================================

(defun evaluate-resource-validators
    (method-safe-p exists-p
     has-if-match if-match-wild if-match-strong
     has-ius ius-newer
     has-if-none-match if-none-match-wild if-none-match-weak
     has-ims ims-not-modified)
  "Exact RFC 9110 Section 13.2.2 precondition precedence matching
`crates/effect_server/src/validators.rs::ResourceValidators::evaluate_headers` 1:1.
All 12 inputs are booleans. Returns `:proceed`, `:not-modified` (304), or
`:precondition-failed` (412)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ;; Step 1: If-Match (when present, masks If-Unmodified-Since)
    (has-if-match
     (if (and exists-p (or if-match-wild if-match-strong))
         ;; Continue to Step 3 (If-None-Match) / Step 4 (If-Modified-Since)
         (cond
           (has-if-none-match
            (if (and exists-p (or if-none-match-wild if-none-match-weak))
                (if method-safe-p :not-modified :precondition-failed)
              :proceed))
           ((and method-safe-p has-ims exists-p ims-not-modified)
            :not-modified)
           (t :proceed))
       :precondition-failed))
    ;; Step 2: If-Unmodified-Since (evaluated only when If-Match is absent)
    ((and has-ius exists-p ius-newer)
     :precondition-failed)
    ;; Step 3: If-None-Match (when present, masks If-Modified-Since)
    (has-if-none-match
     (if (and exists-p (or if-none-match-wild if-none-match-weak))
         (if method-safe-p :not-modified :precondition-failed)
       :proceed))
    ;; Step 4: If-Modified-Since (evaluated only for safe GET/HEAD when If-None-Match is absent)
    ((and method-safe-p has-ims exists-p ims-not-modified)
     :not-modified)
    (t
     :proceed)))

;;; ===========================================================================
;;; 8. `Representations` Offer Validation & `Vary` / `HEAD` Decision Kernel
;;; ===========================================================================

(defun srv-rep-offer-list-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (consp (car xs))
         (stringp (caar xs))
         (> (length (caar xs)) 0)
         (or (null (cdar xs)) (stringp (cdar xs)))
         (srv-rep-offer-list-p (cdr xs)))))

(local
 (defthm srv-rep-offer-list-p-implies-true-listp
   (implies (srv-rep-offer-list-p xs)
            (true-listp xs))
   :rule-classes (:rewrite :forward-chaining)))

(defun srv-rep-offers-unique-p (xs)
  (declare (xargs :guard (srv-rep-offer-list-p xs) :verify-guards t))
  (if (atom xs)
      t
    (and (not (member-equal (car xs) (cdr xs)))
         (srv-rep-offers-unique-p (cdr xs)))))

(defun validate-representation-offers (offers)
  "Validate a non-empty, duplicate-free list of `(media-type . optional-language)` offers."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (srv-rep-offer-list-p offers)) (list :err :invalid-offers))
    ((atom offers) (list :err :invalid-offers))
    ((not (srv-rep-offers-unique-p offers)) (list :err :invalid-offers))
    (t (list :ok (len offers)))))

(defun select-representation-decision (offers-valid-p matched-index is-head-p)
  "Representations decision kernel matching `crates/effect_server/src/reply.rs::choose_response_body`:
- Rejects invalid/empty/duplicate offers with `(:err :invalid-offers)`.
- On no match (`matched-index = nil`), returns `(:not-acceptable 406 t nil nil)`
  (`vary-p = t`, `invoke-renderer-p = nil`).
- On match (`(natp matched-index)`), returns `(:ok 200 t (not is-head-p) matched-index)`
  (`vary-p = t`, `HEAD` never invokes renderer)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (booleanp offers-valid-p))
     (list :err :invalid-offers))
    ((not offers-valid-p)
     (list :err :invalid-offers))
    ((not (booleanp is-head-p))
     (list :err :invalid-arg))
    ((null matched-index)
     (list :not-acceptable 406 t nil nil))
    ((natp matched-index)
     (list :ok 200 t (if is-head-p nil t) matched-index))
    (t
     (list :err :invalid-match-index))))

(defun rep-decision-tag (d)
  (declare (xargs :guard (true-listp d) :verify-guards t))
  (nth 0 d))

(defun rep-decision-status (d)
  (declare (xargs :guard (true-listp d) :verify-guards t))
  (nth 1 d))

(defun rep-decision-vary-p (d)
  (declare (xargs :guard (true-listp d) :verify-guards t))
  (nth 2 d))

(defun rep-decision-invoke-renderer-p (d)
  (declare (xargs :guard (true-listp d) :verify-guards t))
  (nth 3 d))

(defun rep-decision-index (d)
  (declare (xargs :guard (true-listp d) :verify-guards t))
  (nth 4 d))

;;; ===========================================================================
;;; 9. RFC 6265 / 6265bis `ReplyCookie` Attribute & Deletion Validator
;;; ===========================================================================

(defun srv-cookie-tchar-code-p (code)
  "RFC 6265 §4.1.1 / RFC 9110 token byte: ASCII graphic (33..126) excluding separators."
  (declare (xargs :guard (natp code) :verify-guards t))
  (if (and (>= code 33)
           (<= code 126)
           (not (equal code 40))  ; (
           (not (equal code 41))  ; )
           (not (equal code 60))  ; <
           (not (equal code 62))  ; >
           (not (equal code 64))  ; @
           (not (equal code 44))  ; ,
           (not (equal code 59))  ; ;
           (not (equal code 58))  ; :
           (not (equal code 92))  ; \
           (not (equal code 34))  ; "
           (not (equal code 47))  ; /
           (not (equal code 91))  ; [
           (not (equal code 93))  ; ]
           (not (equal code 63))  ; ?
           (not (equal code 61))  ; =
           (not (equal code 123)) ; {
           (not (equal code 125))) ; }
      t
    nil))

(defun srv-cookie-name-scan (s idx)
  (declare (xargs :guard (and (stringp s) (natp idx) (<= idx (length s)))
                  :measure (nfix (- (length s) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (< idx (length s))))
      t
    (and (srv-cookie-tchar-code-p (char-code (char s idx)))
         (srv-cookie-name-scan s (+ idx 1)))))

(defun srv-cookie-token-valid-p (s)
  "T iff `s` is a non-empty RFC 6265 cookie name token."
  (declare (xargs :guard t :verify-guards t))
  (if (and (stringp s)
           (> (length s) 0)
           (srv-cookie-name-scan s 0))
      t
    nil))

(defun srv-cookie-prefix-at-p (s prefix idx)
  (declare (xargs :guard (and (stringp s) (stringp prefix)
                              (natp idx)
                              (<= idx (length prefix))
                              (<= (length prefix) (length s)))
                  :measure (nfix (- (length prefix) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (stringp prefix) (natp idx)
                (< idx (length prefix)) (< idx (length s))))
      t
    (and (equal (char s idx) (char prefix idx))
         (srv-cookie-prefix-at-p s prefix (+ idx 1)))))

(defun srv-cookie-starts-with-p (s prefix)
  "T iff string `s` begins with `prefix`."
  (declare (xargs :guard (and (stringp s) (stringp prefix)) :verify-guards t))
  (if (and (<= (length prefix) (length s))
           (srv-cookie-prefix-at-p s prefix 0))
      t
    nil))

(defun srv-cookie-av-value-scan (s idx)
  "RFC 6265 attribute-value scan: visible ASCII + space (`32..126`) excluding `;` (59)."
  (declare (xargs :guard (and (stringp s) (natp idx) (<= idx (length s)))
                  :measure (nfix (- (length s) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (< idx (length s))))
      t
    (let ((code (char-code (char s idx))))
      (and (>= code 32)
           (<= code 126)
           (not (equal code 59))
           (srv-cookie-av-value-scan s (+ idx 1))))))

(defun srv-cookie-domain-scan (s idx)
  "RFC 6265 Domain attribute scan: printable non-space ASCII (`33..126`) excluding `;` (59)."
  (declare (xargs :guard (and (stringp s) (natp idx) (<= idx (length s)))
                  :measure (nfix (- (length s) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (< idx (length s))))
      t
    (let ((code (char-code (char s idx))))
      (and (>= code 33)
           (<= code 126)
           (not (equal code 59))
           (srv-cookie-domain-scan s (+ idx 1))))))

(defun srv-cookie-same-site-valid-p (same-site)
  "T iff `same-site` is `nil` (unspecified), `:lax`, `:strict`, or `:none`."
  (declare (xargs :guard t :verify-guards t))
  (if (or (null same-site)
          (eq same-site :lax)
          (eq same-site :strict)
          (eq same-site :none))
      t
    nil))

(defun validate-reply-cookie-attrs-p (name path domain secure http-only same-site)
  "Fail-closed RFC 6265 / RFC 6265bis `ReplyCookie` attribute validator matching
`crates/mandrill_runtime/src/http.rs` and `cl/effect_server/server.lisp`:
- `name`: non-empty RFC 6265 token
- `path`: valid RFC 6265 attribute-value string
- `domain`: `nil` or non-empty valid domain attribute string
- `secure`, `http-only`: booleans
- `same-site`: `nil`, `:lax`, `:strict`, or `:none`
- `SameSite=None => Secure`
- `__Secure-` prefix => `Secure`
- `__Host-` prefix => `Secure`, `Path=/`, and `Domain` absent (`nil`)."
  (declare (xargs :guard t :verify-guards t))
  (if (and (srv-cookie-token-valid-p name)
           (stringp path)
           (srv-cookie-av-value-scan path 0)
           (or (null domain)
               (and (stringp domain)
                    (> (length domain) 0)
                    (srv-cookie-domain-scan domain 0)))
           (booleanp secure)
           (booleanp http-only)
           (srv-cookie-same-site-valid-p same-site)
           (or (not (eq same-site :none)) secure)
           (or (not (srv-cookie-starts-with-p name "__Secure-")) secure)
           (or (not (srv-cookie-starts-with-p name "__Host-"))
               (and secure
                    (equal path "/")
                    (null domain))))
      t
    nil))

(defun validate-reply-cookie-deletion-p
    (name path domain secure http-only same-site max-age-secs expires-epoch-p)
  "Fail-closed RFC 6265 / RFC 6265bis deletion `ReplyCookie` validator:
requires valid cookie attributes plus immediate expiration (`Max-Age=0` and
`Expires=Thu, 01 Jan 1970 00:00:00 GMT`)."
  (declare (xargs :guard t :verify-guards t))
  (if (and (validate-reply-cookie-attrs-p name path domain secure http-only same-site)
           (equal max-age-secs 0)
           (equal expires-epoch-p t))
      t
    nil))
