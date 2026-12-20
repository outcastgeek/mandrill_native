;;;; CFFI bindings for `crates/effect` core runtime utilities (`c_api_core.rs`):
;;;; Cron evaluation, regional TTL cache, CSPRNG random bytes, Config env lookup,
;;;; regional `JsonWriter`, and outbound async HTTP client.

(in-package #:mandrill-ffi)

;; Raw C-ABI Entrypoints ------------------------------------------------------

(def-rt-cfun "mandrill_effect_cron_next_utc" %effect-cron-next-utc
  ((runtime :pointer) (expr-ptr :pointer) (expr-len mandrill-usize)
   (after-epoch-ms :int64) (out-next-epoch-ms :pointer)))

(def-rt-cfun "mandrill_effect_cache_configure" %effect-cache-configure
  ((runtime :pointer) (max-entries mandrill-usize) (max-total-bytes mandrill-usize)))

(def-rt-cfun "mandrill_effect_cache_put" %effect-cache-put
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)
   (val-ptr :pointer) (val-len mandrill-usize) (ttl-ms :uint64)))

(def-rt-cfun "mandrill_effect_cache_get" %effect-cache-get
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_cache_invalidate" %effect-cache-invalidate
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_cache_clear" %effect-cache-clear
  ((runtime :pointer)))

(def-rt-cfun "mandrill_effect_random_bytes" %effect-random-bytes
  ((runtime :pointer) (out-ptr :pointer) (out-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_random_u64" %effect-random-u64
  ((runtime :pointer) (out :pointer)))

(def-rt-cfun "mandrill_effect_random_range" %effect-random-range
  ((runtime :pointer) (lo :uint64) (hi :uint64) (out :pointer)))

(def-rt-cfun "mandrill_effect_metric_counter_inc" %effect-metric-counter-inc
  ((runtime :pointer) (name-ptr :pointer) (name-len mandrill-usize) (delta :uint64)))

(def-rt-cfun "mandrill_effect_metric_gauge_set" %effect-metric-gauge-set
  ((runtime :pointer) (name-ptr :pointer) (name-len mandrill-usize) (value :double)))

(def-rt-cfun "mandrill_effect_metric_histogram_observe" %effect-metric-histogram-observe
  ((runtime :pointer) (name-ptr :pointer) (name-len mandrill-usize) (value :double)))

(def-rt-cfun "mandrill_effect_config_env_get" %effect-config-env-get
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_json_writer_begin" %effect-json-writer-begin
  ((runtime :pointer) (max-bytes mandrill-usize) (out-writer-id :pointer)))

(def-rt-cfun "mandrill_effect_json_writer_begin_object" %effect-json-writer-begin-object
  ((runtime :pointer) (writer-id :uint64)))

(def-rt-cfun "mandrill_effect_json_writer_end_object" %effect-json-writer-end-object
  ((runtime :pointer) (writer-id :uint64)))

(def-rt-cfun "mandrill_effect_json_writer_begin_array" %effect-json-writer-begin-array
  ((runtime :pointer) (writer-id :uint64)))

(def-rt-cfun "mandrill_effect_json_writer_end_array" %effect-json-writer-end-array
  ((runtime :pointer) (writer-id :uint64)))

(def-rt-cfun "mandrill_effect_json_writer_field_str" %effect-json-writer-field-str
  ((runtime :pointer) (writer-id :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (val-ptr :pointer) (val-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_json_writer_field_i64" %effect-json-writer-field-i64
  ((runtime :pointer) (writer-id :uint64)
   (key-ptr :pointer) (key-len mandrill-usize) (value :int64)))

(def-rt-cfun "mandrill_effect_json_writer_field_bool" %effect-json-writer-field-bool
  ((runtime :pointer) (writer-id :uint64)
   (key-ptr :pointer) (key-len mandrill-usize) (value :uint32)))

(def-rt-cfun "mandrill_effect_json_writer_field_f64" %effect-json-writer-field-f64
  ((runtime :pointer) (writer-id :uint64)
   (key-ptr :pointer) (key-len mandrill-usize) (value :double)))

(def-rt-cfun "mandrill_effect_json_writer_field_null" %effect-json-writer-field-null
  ((runtime :pointer) (writer-id :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_json_writer_key" %effect-json-writer-key
  ((runtime :pointer) (writer-id :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_json_writer_value_str" %effect-json-writer-value-str
  ((runtime :pointer) (writer-id :uint64)
   (val-ptr :pointer) (val-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_json_writer_value_i64" %effect-json-writer-value-i64
  ((runtime :pointer) (writer-id :uint64) (value :int64)))

(def-rt-cfun "mandrill_effect_json_writer_value_f64" %effect-json-writer-value-f64
  ((runtime :pointer) (writer-id :uint64) (value :double)))

(def-rt-cfun "mandrill_effect_json_writer_value_bool" %effect-json-writer-value-bool
  ((runtime :pointer) (writer-id :uint64) (value :uint8)))

(def-rt-cfun "mandrill_effect_json_writer_value_null" %effect-json-writer-value-null
  ((runtime :pointer) (writer-id :uint64)))

(def-rt-cfun "mandrill_effect_json_writer_release" %effect-json-writer-release
  ((runtime :pointer) (writer-id :uint64)))

(def-rt-cfun "mandrill_effect_json_writer_finish" %effect-json-writer-finish
  ((runtime :pointer) (writer-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_json_parse" %effect-json-parse
  ((json-ptr :pointer) (json-len mandrill-usize) (max-depth :uint32)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_http_client_submit" %effect-http-client-submit
  ((runtime :pointer) (op-id :uint64) (req :pointer) (max-response-bytes mandrill-usize)))

(def-rt-cfun "mandrill_effect_http_client_take_response" %effect-http-client-take-response
  ((runtime :pointer) (handle-id :uint64) (out-status :pointer)
   (out-headers-ptr :pointer) (out-headers-cap mandrill-usize) (out-headers-len :pointer)
   (out-body-ptr :pointer) (out-body-cap mandrill-usize) (out-body-len :pointer)))

(def-rt-cfun "mandrill_effect_http_client_release" %effect-http-client-release
  ((runtime :pointer) (handle-id :uint64)))

;; Public High-Level Wrappers -------------------------------------------------

(defun effect-cron-next-utc (runtime expr after-epoch-ms)
  (with-utf8-foreign-slice (expr-ptr expr-len expr)
    (with-out-scalar (out-next :int64)
      (%effect-cron-next-utc runtime expr-ptr expr-len after-epoch-ms out-next))))

(defun effect-cache-configure (runtime max-entries max-total-bytes)
  (%effect-cache-configure runtime max-entries max-total-bytes))

(defun effect-cache-put (runtime key value ttl-ms)
  (with-foreign-slices ((k-ptr k-len key :bytes) (v-ptr v-len value :bytes))
    (%effect-cache-put runtime k-ptr k-len v-ptr v-len ttl-ms)))

(defun effect-cache-get (runtime key &key (capacity 0) (as-string nil))
  (with-bytes-foreign-slice (k-ptr k-len key)
    (call-with-resizable-out-decoded capacity as-string
      (lambda (out-ptr out-cap out-len)
        (%effect-cache-get runtime k-ptr k-len out-ptr out-cap out-len)))))

(defun effect-cache-invalidate (runtime key)
  (with-bytes-foreign-slice (k-ptr k-len key)
    (%effect-cache-invalidate runtime k-ptr k-len)))

(defun effect-cache-clear (runtime)
  "Evict every entry from the regional TTL cache and return 100% of its buffers."
  (%effect-cache-clear runtime))

(defun effect-random-bytes (runtime byte-count)
  (declare (type (integer 0 *) byte-count))
  (with-foreign-out-buffer (out-ptr out-cap byte-count)
    (let ((status (%effect-random-bytes runtime out-ptr out-cap)))
      (if (= status +mandrill-status-ok+)
          (values status (read-foreign-octets out-ptr byte-count))
          (values status nil)))))

(defun effect-random-u64 (runtime)
  "Generate a cryptographically uniform `u64` from OS CSPRNG entropy. Returns `(values status u64-or-nil)`."
  (with-out-scalar (out-val :uint64)
    (%effect-random-u64 runtime out-val)))

(defun effect-random-range (runtime lo hi)
  "Generate a cryptographically uniform `u64` in `[LO, HI)` via unbiased rejection sampling."
  (with-out-scalar (out-val :uint64)
    (%effect-random-range runtime lo hi out-val)))

(defun effect-metric-counter-inc (runtime name delta)
  "Increment a named counter metric via `effect::MemoryMetricRecorder`."
  (with-utf8-foreign-slice (n-ptr n-len name)
    (%effect-metric-counter-inc runtime n-ptr n-len delta)))

(defun effect-metric-gauge-set (runtime name value)
  "Set a finite floating-point gauge metric via `effect::MemoryMetricRecorder`."
  (with-utf8-foreign-slice (n-ptr n-len name)
    (%effect-metric-gauge-set runtime n-ptr n-len (coerce value 'double-float))))

(defun effect-metric-histogram-observe (runtime name value)
  "Observe a finite floating-point histogram sample via `EffectOpsState`."
  (with-utf8-foreign-slice (n-ptr n-len name)
    (%effect-metric-histogram-observe runtime n-ptr n-len (coerce value 'double-float))))

(defun effect-config-env-get (runtime key &optional (capacity 0))
  "Read environment variable KEY through Rust `Config` with two-phase sizing."
  (with-utf8-foreign-slice (k-ptr k-len key)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-config-env-get runtime k-ptr k-len out-ptr out-cap out-len)))))

(defun effect-json-writer-begin (runtime &optional (max-bytes 0))
  (with-out-scalar (out-id :uint64)
    (%effect-json-writer-begin runtime max-bytes out-id)))

(defun effect-json-writer-begin-object (runtime writer-id) (%effect-json-writer-begin-object runtime writer-id))
(defun effect-json-writer-end-object (runtime writer-id)   (%effect-json-writer-end-object runtime writer-id))
(defun effect-json-writer-begin-array (runtime writer-id)  (%effect-json-writer-begin-array runtime writer-id))
(defun effect-json-writer-end-array (runtime writer-id)    (%effect-json-writer-end-array runtime writer-id))

(defun effect-json-writer-field-str (runtime writer-id key value)
  (with-foreign-slices ((k-ptr k-len key) (v-ptr v-len value))
    (%effect-json-writer-field-str runtime writer-id k-ptr k-len v-ptr v-len)))

(defun effect-json-writer-field-i64 (runtime writer-id key value)
  (with-utf8-foreign-slice (k-ptr k-len key)
    (%effect-json-writer-field-i64 runtime writer-id k-ptr k-len value)))

(defun effect-json-writer-field-bool (runtime writer-id key value)
  (with-utf8-foreign-slice (k-ptr k-len key)
    (%effect-json-writer-field-bool runtime writer-id k-ptr k-len (if value 1 0))))

(defun effect-json-writer-field-f64 (runtime writer-id key value)
  (with-utf8-foreign-slice (k-ptr k-len key)
    (%effect-json-writer-field-f64 runtime writer-id k-ptr k-len (coerce value 'double-float))))

(defun effect-json-writer-field-null (runtime writer-id key)
  (with-utf8-foreign-slice (k-ptr k-len key)
    (%effect-json-writer-field-null runtime writer-id k-ptr k-len)))

(defun effect-json-writer-key (runtime writer-id key)
  (with-utf8-foreign-slice (k-ptr k-len key)
    (%effect-json-writer-key runtime writer-id k-ptr k-len)))

(defun effect-json-writer-value-str (runtime writer-id value)
  (with-utf8-foreign-slice (v-ptr v-len value)
    (%effect-json-writer-value-str runtime writer-id v-ptr v-len)))

(defun effect-json-writer-value-i64 (runtime writer-id value)
  (%effect-json-writer-value-i64 runtime writer-id value))

(defun effect-json-writer-value-f64 (runtime writer-id value)
  (%effect-json-writer-value-f64 runtime writer-id (coerce value 'double-float)))

(defun effect-json-writer-value-bool (runtime writer-id value)
  (%effect-json-writer-value-bool runtime writer-id (if value 1 0)))

(defun effect-json-writer-value-null (runtime writer-id)
  (%effect-json-writer-value-null runtime writer-id))

(defun effect-json-writer-release (runtime writer-id)
  (%effect-json-writer-release runtime writer-id))

(defun effect-json-writer-finish (runtime writer-id &optional (max-bytes 0))
  "Finalize regional JSON writer with non-destructive two-phase sizing."
  (call-with-resizable-out-string max-bytes
    (lambda (out-ptr out-cap out-len)
      (%effect-json-writer-finish runtime writer-id out-ptr out-cap out-len))))

(defun effect-json-parse (raw-json max-depth &key (capacity 0))
  "Strictly parse RAW-JSON in Rust (`serde_json`) into a compact binary TLV octet vector."
  (with-utf8-foreign-slice (j-ptr j-len raw-json)
    (call-with-resizable-out-decoded capacity nil
      (lambda (out-ptr out-cap out-len)
        (%effect-json-parse j-ptr j-len max-depth out-ptr out-cap out-len)))))

(defun effect-http-client-submit (runtime op-id method url
                                  &key headers body (timeout-ms 0) (max-response-bytes 0))
  (with-foreign-slices ((m-ptr m-len method) (u-ptr u-len url) (b-ptr b-len body :bytes))
    (with-header-pairs (hdr-ptr hdr-count headers)
      (cffi:with-foreign-object (req '(:struct mandrill-http-client-request))
        (set-foreign-slots! req mandrill-http-client-request
          (:slice method m-ptr m-len) (:slice url u-ptr u-len)
          (headers-ptr hdr-ptr) (header-count hdr-count) (timeout-ms timeout-ms)
          (:slice body b-ptr b-len))
        (%effect-http-client-submit runtime op-id req max-response-bytes)))))

(defun effect-http-client-take-response (runtime handle-id
                                         &key (headers-capacity 0) (body-capacity 0) (body-as-string nil))
  "Take a completed outbound HTTP/1.1 client response via atomic two-phase sizing.
Returns `(values status http-status headers-text body)`."
  (cffi:with-foreign-object (out-http-status :uint16)
    (setf (cffi:mem-ref out-http-status :uint16) 0)
    (multiple-value-bind (status headers body)
        (call-with-two-resizable-outs
         (lambda (h-ptr h-cap h-len b-ptr b-cap b-len)
           (%effect-http-client-take-response
            runtime handle-id out-http-status h-ptr h-cap h-len b-ptr b-cap b-len))
         :first-string t
         :second-string body-as-string
         :initial-cap1 headers-capacity
         :initial-cap2 body-capacity)
      (if (= status +mandrill-status-ok+)
          (values status (cffi:mem-ref out-http-status :uint16) headers body)
          (values status 0 nil nil)))))

(defun effect-http-client-release (runtime handle-id)
  "Release a completed outbound HTTP/1.1 client response handle without consuming it."
  (%effect-http-client-release runtime handle-id))
