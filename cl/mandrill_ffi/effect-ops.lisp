;;;; CFFI bindings for `crates/effect` core runtime utilities (`c_api_core.rs`):
;;;; Cron evaluation, regional TTL cache, CSPRNG random bytes, Config env lookup,
;;;; regional `JsonWriter`, and outbound async HTTP client.

(in-package #:mandrill-ffi)

;; Raw C-ABI Entrypoints ------------------------------------------------------

(def-rt-cfun "mandrill_effect_cron_next_utc" %effect-cron-next-utc
  ((runtime :pointer) (expr-ptr :pointer) (expr-len mandrill-usize)
   (after-epoch-ms :int64) (out-next-epoch-ms :pointer)))

(def-rt-cfun "mandrill_effect_cron_occurrences_between" %effect-cron-occurrences-between
  ((runtime :pointer) (expr-ptr :pointer) (expr-len mandrill-usize)
   (day-match :uint32) (offset-secs :int32) (gap-policy :uint32) (overlap-policy :uint32)
   (max-days mandrill-usize) (max-candidates mandrill-usize)
   (after-ms :int64) (through-ms :int64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_cron_due" %effect-cron-due
  ((runtime :pointer) (expr-ptr :pointer) (expr-len mandrill-usize)
   (day-match :uint32) (offset-secs :int32) (gap-policy :uint32) (overlap-policy :uint32)
   (missed-policy :uint32) (max-days mandrill-usize) (max-candidates mandrill-usize)
   (after-ms :int64) (now-ms :int64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_cron_eval_dst_window" %effect-cron-eval-dst-window
  ((runtime :pointer) (expr-ptr :pointer) (expr-len mandrill-usize)
   (day-match :uint32) (before-offset-secs :int32) (after-offset-secs :int32)
   (transition-utc-ms :int64) (gap-policy :uint32) (overlap-policy :uint32)
   (max-days mandrill-usize) (max-candidates mandrill-usize)
   (after-ms :int64) (through-ms :int64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_cache_configure" %effect-cache-configure
  ((runtime :pointer) (max-entries mandrill-usize) (max-total-bytes mandrill-usize)))

(def-rt-cfun "mandrill_effect_cache_configure_ex" %effect-cache-configure-ex
  ((runtime :pointer) (max-entries mandrill-usize) (max-total-bytes mandrill-usize)
   (default-ttl-ms :uint64) (max-active mandrill-usize)))

(def-rt-cfun "mandrill_effect_cache_put" %effect-cache-put
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)
   (val-ptr :pointer) (val-len mandrill-usize) (ttl-ms :uint64)))

(def-rt-cfun "mandrill_effect_cache_get" %effect-cache-get
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_cache_get_observed" %effect-cache-get-observed
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer) (out-observation :pointer)))

(def-rt-cfun "mandrill_effect_cache_try_get" %effect-cache-try-get
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer) (out-found :pointer)))

(def-rt-cfun "mandrill_effect_cache_contains" %effect-cache-contains
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize) (out-present :pointer)))

(def-rt-cfun "mandrill_effect_cache_stats" %effect-cache-stats
  ((runtime :pointer) (out-entries :pointer) (out-total-bytes :pointer)))

(def-rt-cfun "mandrill_effect_cache_refresh" %effect-cache-refresh
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)
   (val-ptr :pointer) (val-len mandrill-usize) (ttl-ms :uint64)))

(def-rt-cfun "mandrill_effect_cache_get_or_compute_begin" %effect-cache-get-or-compute-begin
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)
   (out-observation :pointer) (out-token :pointer)))

(def-rt-cfun "mandrill_effect_cache_get_or_compute_complete" %effect-cache-get-or-compute-complete
  ((runtime :pointer) (token :uint64)
   (val-ptr :pointer) (val-len mandrill-usize) (ttl-ms :uint64) (failed :uint32)))

(def-rt-cfun "mandrill_effect_cache_invalidate" %effect-cache-invalidate
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_cache_clear" %effect-cache-clear
  ((runtime :pointer)))

(def-rt-cfun "mandrill_effect_weak_cache_create" %effect-weak-cache-create
  ((runtime :pointer) (associations mandrill-usize) (active mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_weak_cache_put_or_get" %effect-weak-cache-put-or-get
  ((runtime :pointer) (id :uint64)
   (partition-ptr :pointer) (partition-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize)
   (val-ptr :pointer) (val-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_weak_cache_invalidate" %effect-weak-cache-invalidate
  ((runtime :pointer) (id :uint64) (key-ptr :pointer) (key-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_weak_cache_destroy" %effect-weak-cache-destroy
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_dep_cache_create" %effect-dep-cache-create
  ((runtime :pointer) (max-entries mandrill-usize) (max-active mandrill-usize)
   (max-deps mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_dep_cache_set" %effect-dep-cache-set
  ((runtime :pointer) (id :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (val-ptr :pointer) (val-len mandrill-usize)
   (dep-slices :pointer) (dep-count mandrill-usize)))

(def-rt-cfun "mandrill_effect_dep_cache_get" %effect-dep-cache-get
  ((runtime :pointer) (id :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_dep_cache_invalidate_key" %effect-dep-cache-invalidate-key
  ((runtime :pointer) (id :uint64) (key-ptr :pointer) (key-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_dep_cache_invalidate_dep" %effect-dep-cache-invalidate-dep
  ((runtime :pointer) (id :uint64) (dep-ptr :pointer) (dep-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_dep_cache_clear" %effect-dep-cache-clear
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_dep_cache_destroy" %effect-dep-cache-destroy
  ((runtime :pointer) (id :uint64)))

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

(def-rt-cfun "mandrill_effect_metric_recorder_create" %effect-metric-recorder-create
  ((runtime :pointer) (series-cap mandrill-usize) (labels-per-series mandrill-usize)
   (bytes-per-series mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_metric_record_labeled" %effect-metric-record-labeled
  ((runtime :pointer) (recorder-id :uint64)
   (name-ptr :pointer) (name-len mandrill-usize)
   (kind-raw :uint32) (domain-raw :uint32)
   (label-pairs :pointer) (label-count mandrill-usize)
   (i128-lo :uint64) (i128-hi :int64) (f64-val :double) (latency-ns :uint64)))

(def-rt-cfun "mandrill_effect_metric_series_count" %effect-metric-series-count
  ((runtime :pointer) (recorder-id :uint64) (out-count :pointer)))

(def-rt-cfun "mandrill_effect_metric_snapshot_json" %effect-metric-snapshot-json
  ((runtime :pointer) (recorder-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_metric_recorder_destroy" %effect-metric-recorder-destroy
  ((runtime :pointer) (recorder-id :uint64)))

(def-rt-cfun "mandrill_effect_config_env_get" %effect-config-env-get
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_config_store_create" %effect-config-store-create
  ((runtime :pointer) (entries mandrill-usize) (max-segments mandrill-usize)
   (key-bytes mandrill-usize) (out-id :pointer)))

(def-rt-cfun "mandrill_effect_config_store_set_json" %effect-config-store-set-json
  ((runtime :pointer) (id :uint64)
   (path-slices :pointer) (path-count mandrill-usize)
   (json-ptr :pointer) (json-len mandrill-usize)))

(def-rt-cfun "mandrill_effect_config_store_remove" %effect-config-store-remove
  ((runtime :pointer) (id :uint64) (path-slices :pointer) (path-count mandrill-usize)))

(def-rt-cfun "mandrill_effect_config_store_get" %effect-config-store-get
  ((runtime :pointer) (id :uint64)
   (path-slices :pointer) (path-count mandrill-usize)
   (default-json-ptr :pointer) (default-json-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_config_store_destroy" %effect-config-store-destroy
  ((runtime :pointer) (id :uint64)))

(def-rt-cfun "mandrill_effect_json_writer_begin" %effect-json-writer-begin
  ((runtime :pointer) (max-bytes mandrill-usize) (out-writer-id :pointer)))

(def-rt-cfun "mandrill_effect_json_writer_begin_with_depth" %effect-json-writer-begin-with-depth
  ((runtime :pointer) (max-bytes mandrill-usize) (max-depth mandrill-usize)
   (out-writer-id :pointer)))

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

(def-rt-cfun "mandrill_effect_json_writer_field_u64" %effect-json-writer-field-u64
  ((runtime :pointer) (writer-id :uint64)
   (key-ptr :pointer) (key-len mandrill-usize) (value :uint64)))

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

(def-rt-cfun "mandrill_effect_json_writer_value_u64" %effect-json-writer-value-u64
  ((runtime :pointer) (writer-id :uint64) (value :uint64)))

(def-rt-cfun "mandrill_effect_json_writer_value_number_token" %effect-json-writer-value-number-token
  ((runtime :pointer) (writer-id :uint64) (token-ptr :pointer) (token-len mandrill-usize)))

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

(def-rt-cfun "mandrill_effect_json_parse_ex" %effect-json-parse-ex
  ((runtime :pointer) (json-ptr :pointer) (json-len mandrill-usize)
   (max-bytes mandrill-usize) (max-depth :uint32)
   (error-mode :uint32) (unknown-fields :uint32) (dup-fields :uint32)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_decimal_validate" %effect-decimal-validate
  ((runtime :pointer) (text-ptr :pointer) (text-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_exact_number_compare" %effect-exact-number-compare
  ((runtime :pointer) (a-ptr :pointer) (a-len mandrill-usize)
   (b-ptr :pointer) (b-len mandrill-usize) (max-digits mandrill-usize) (out-ord :pointer)))

(def-rt-cfun "mandrill_effect_exact_number_multiple_of" %effect-exact-number-multiple-of
  ((runtime :pointer) (val-ptr :pointer) (val-len mandrill-usize)
   (div-ptr :pointer) (div-len mandrill-usize) (max-digits mandrill-usize) (out-bool :pointer)))

(def-rt-cfun "mandrill_effect_schema_export_json_schema" %effect-schema-export-json-schema
  ((runtime :pointer) (kind-spec-ptr :pointer) (kind-spec-len mandrill-usize)
   (max-depth mandrill-usize) (max-nodes mandrill-usize) (max-defs mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_pattern_matches" %effect-pattern-matches
  ((runtime :pointer) (pattern-ptr :pointer) (pattern-len mandrill-usize)
   (text-ptr :pointer) (text-len mandrill-usize)
   (max-bytes mandrill-usize) (max-depth mandrill-usize) (max-steps mandrill-usize)
   (out-bool :pointer)))

(def-rt-cfun "mandrill_effect_frame_encode" %effect-frame-encode
  ((runtime :pointer) (payload-ptr :pointer) (payload-len mandrill-usize)
   (max-payload mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_frame_decode" %effect-frame-decode
  ((runtime :pointer) (bytes-ptr :pointer) (bytes-len mandrill-usize)
   (max-payload mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_ndjson_decode" %effect-ndjson-decode
  ((runtime :pointer) (bytes-ptr :pointer) (bytes-len mandrill-usize)
   (max-line mandrill-usize) (flags :uint32)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_schema_binary_encode" %effect-schema-binary-encode
  ((runtime :pointer)
   (schema-spec-ptr :pointer) (schema-spec-len mandrill-usize)
   (schema-name-ptr :pointer) (schema-name-len mandrill-usize)
   (schema-version :uint64)
   (json-ptr :pointer) (json-len mandrill-usize)
   (max-bytes mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_schema_binary_decode" %effect-schema-binary-decode
  ((runtime :pointer)
   (schema-spec-ptr :pointer) (schema-spec-len mandrill-usize)
   (schema-name-ptr :pointer) (schema-name-len mandrill-usize)
   (schema-version :uint64)
   (bin-ptr :pointer) (bin-len mandrill-usize)
   (max-bytes mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_schema_binary_roundtrip" %effect-schema-binary-roundtrip
  ((runtime :pointer)
   (schema-spec-ptr :pointer) (schema-spec-len mandrill-usize)
   (schema-name-ptr :pointer) (schema-name-len mandrill-usize)
   (schema-version :uint64)
   (json-ptr :pointer) (json-len mandrill-usize)
   (max-bytes mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_primary_key_encode" %effect-primary-key-encode
  ((runtime :pointer)
   (domain-ptr :pointer) (domain-len mandrill-usize)
   (namespace-ptr :pointer) (namespace-len mandrill-usize)
   (seg-kinds :pointer) (seg-slices :pointer) (seg-u64s :pointer) (seg-count mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_effect_primary_key_validate" %effect-primary-key-validate
  ((runtime :pointer)
   (domain-ptr :pointer) (domain-len mandrill-usize)
   (encoded-ptr :pointer) (encoded-len mandrill-usize)))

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

;; Phase R10 Core Wrappers: Cron, Cache, WeakCache, DependencyCache, Metrics,
;; ConfigStore, JsonWriter, Schema, Encoding, & PrimaryKey --------------------

(defun effect-cron-occurrences-between (runtime expr day-match offset-secs gap-policy overlap-policy
                                        max-days max-candidates after-ms through-ms
                                        &optional (capacity 0))
  (with-utf8-foreign-slice (e-ptr e-len expr)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-cron-occurrences-between
         runtime e-ptr e-len day-match offset-secs gap-policy overlap-policy
         max-days max-candidates after-ms through-ms out-ptr out-cap out-len)))))

(defun effect-cron-due (runtime expr day-match offset-secs gap-policy overlap-policy missed-policy
                        max-days max-candidates after-ms now-ms &optional (capacity 0))
  (with-utf8-foreign-slice (e-ptr e-len expr)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-cron-due
         runtime e-ptr e-len day-match offset-secs gap-policy overlap-policy missed-policy
         max-days max-candidates after-ms now-ms out-ptr out-cap out-len)))))

(defun effect-cron-eval-dst-window (runtime expr day-match before-offset-secs after-offset-secs
                                    transition-utc-ms gap-policy overlap-policy
                                    max-days max-candidates after-ms through-ms
                                    &optional (capacity 0))
  (with-utf8-foreign-slice (e-ptr e-len expr)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-cron-eval-dst-window
         runtime e-ptr e-len day-match before-offset-secs after-offset-secs transition-utc-ms
         gap-policy overlap-policy max-days max-candidates after-ms through-ms
         out-ptr out-cap out-len)))))

(defun effect-cache-configure-ex (runtime max-entries max-total-bytes default-ttl-ms max-active)
  (%effect-cache-configure-ex runtime max-entries max-total-bytes default-ttl-ms max-active))

(defun effect-cache-get-observed (runtime key &key (capacity 0) (as-string nil))
  "Return `(values status payload observation-code)` (`0=Retained`, `1=Shared`, `2=Loaded`)."
  (with-bytes-foreign-slice (k-ptr k-len key)
    (cffi:with-foreign-object (out-obs :uint32)
      (setf (cffi:mem-ref out-obs :uint32) 0)
      (multiple-value-bind (st payload)
          (call-with-resizable-out-decoded capacity as-string
            (lambda (out-ptr out-cap out-len)
              (%effect-cache-get-observed runtime k-ptr k-len out-ptr out-cap out-len out-obs)))
        (if (= st +mandrill-status-ok+)
            (values st payload (cffi:mem-ref out-obs :uint32))
            (values st nil 0))))))

(defun effect-cache-try-get (runtime key &key (capacity 0) (as-string nil))
  "Non-loading lookup returning `(values status found-p payload)`."
  (with-bytes-foreign-slice (k-ptr k-len key)
    (cffi:with-foreign-object (out-found :uint32)
      (setf (cffi:mem-ref out-found :uint32) 0)
      (multiple-value-bind (st payload)
          (call-with-resizable-out-decoded capacity as-string
            (lambda (out-ptr out-cap out-len)
              (%effect-cache-try-get runtime k-ptr k-len out-ptr out-cap out-len out-found)))
        (if (= st +mandrill-status-ok+)
            (let ((found-p (not (zerop (cffi:mem-ref out-found :uint32)))))
              (values st found-p (when found-p payload)))
            (values st nil nil))))))

(defun effect-cache-contains (runtime key)
  "Return `(values status present-p)`."
  (with-bytes-foreign-slice (k-ptr k-len key)
    (multiple-value-bind (st val)
        (with-out-scalar (out-present :uint32)
          (%effect-cache-contains runtime k-ptr k-len out-present))
      (if (= st +mandrill-status-ok+)
          (values st (not (zerop val)))
          (values st nil)))))

(defun effect-cache-stats (runtime)
  "Return `(values status entries total-bytes)`."
  (cffi:with-foreign-objects ((out-entries 'mandrill-usize) (out-bytes 'mandrill-usize))
    (setf (cffi:mem-ref out-entries 'mandrill-usize) 0
          (cffi:mem-ref out-bytes 'mandrill-usize) 0)
    (let ((st (%effect-cache-stats runtime out-entries out-bytes)))
      (if (= st +mandrill-status-ok+)
          (values st
                  (cffi:mem-ref out-entries 'mandrill-usize)
                  (cffi:mem-ref out-bytes 'mandrill-usize))
          (values st 0 0)))))

(defun effect-cache-refresh (runtime key value ttl-ms)
  (with-foreign-slices ((k-ptr k-len key :bytes) (v-ptr v-len value :bytes))
    (%effect-cache-refresh runtime k-ptr k-len v-ptr v-len ttl-ms)))

(defun effect-cache-get-or-compute-begin (runtime key &key (capacity 0) (as-string nil))
  "Begin single-flight coalesced lookup/compute.
Returns `(values status payload observation-code token)` (`token > 0` when caller is leader)."
  (with-bytes-foreign-slice (k-ptr k-len key)
    (cffi:with-foreign-objects ((out-obs :uint32) (out-tok :uint64))
      (setf (cffi:mem-ref out-obs :uint32) 0
            (cffi:mem-ref out-tok :uint64) 0)
      (multiple-value-bind (st payload)
          (call-with-resizable-out-decoded capacity as-string
            (lambda (out-ptr out-cap out-len)
              (%effect-cache-get-or-compute-begin
               runtime k-ptr k-len out-ptr out-cap out-len out-obs out-tok)))
        (if (= st +mandrill-status-ok+)
            (let ((obs (cffi:mem-ref out-obs :uint32))
                  (tok (cffi:mem-ref out-tok :uint64)))
              (values st (if (zerop tok) payload nil) obs tok))
            (values st nil 0 0))))))

(defun effect-cache-get-or-compute-complete (runtime token value ttl-ms &key (failed nil))
  (with-bytes-foreign-slice (v-ptr v-len value)
    (%effect-cache-get-or-compute-complete runtime token v-ptr v-len ttl-ms (if failed 1 0))))

(defun effect-weak-cache-create (runtime associations active)
  (with-out-scalar (out-id :uint64)
    (%effect-weak-cache-create runtime associations active out-id)))

(defun effect-weak-cache-put-or-get (runtime id partition key val &key (capacity 0) (as-string nil))
  (with-foreign-slices ((p-ptr p-len partition :utf8)
                        (k-ptr k-len key :bytes)
                        (v-ptr v-len val :bytes))
    (call-with-resizable-out-decoded capacity as-string
      (lambda (out-ptr out-cap out-len)
        (%effect-weak-cache-put-or-get
         runtime id p-ptr p-len k-ptr k-len v-ptr v-len out-ptr out-cap out-len)))))

(defun effect-weak-cache-invalidate (runtime id key)
  (with-bytes-foreign-slice (k-ptr k-len key)
    (%effect-weak-cache-invalidate runtime id k-ptr k-len)))

(defun effect-weak-cache-destroy (runtime id)
  (%effect-weak-cache-destroy runtime id))

(defun effect-dep-cache-create (runtime max-entries max-active max-deps)
  (with-out-scalar (out-id :uint64)
    (%effect-dep-cache-create runtime max-entries max-active max-deps out-id)))

(defun effect-dep-cache-set (runtime id key val deps)
  (with-foreign-slices ((k-ptr k-len key :bytes) (v-ptr v-len val :bytes))
    (with-borrowed-slices (d-ptr d-count deps)
      (%effect-dep-cache-set runtime id k-ptr k-len v-ptr v-len d-ptr d-count))))

(defun effect-dep-cache-get (runtime id key &key (capacity 0) (as-string nil))
  (with-bytes-foreign-slice (k-ptr k-len key)
    (call-with-resizable-out-decoded capacity as-string
      (lambda (out-ptr out-cap out-len)
        (%effect-dep-cache-get runtime id k-ptr k-len out-ptr out-cap out-len)))))

(defun effect-dep-cache-invalidate-key (runtime id key)
  (with-bytes-foreign-slice (k-ptr k-len key)
    (%effect-dep-cache-invalidate-key runtime id k-ptr k-len)))

(defun effect-dep-cache-invalidate-dep (runtime id dep)
  (with-bytes-foreign-slice (d-ptr d-len dep)
    (%effect-dep-cache-invalidate-dep runtime id d-ptr d-len)))

(defun effect-dep-cache-clear (runtime id)
  (%effect-dep-cache-clear runtime id))

(defun effect-dep-cache-destroy (runtime id)
  (%effect-dep-cache-destroy runtime id))

(defun effect-metric-recorder-create (runtime series-cap labels-per-series bytes-per-series)
  (with-out-scalar (out-id :uint64)
    (%effect-metric-recorder-create runtime series-cap labels-per-series bytes-per-series out-id)))

(defun effect-metric-record-labeled (runtime recorder-id name kind-raw domain-raw
                                     &key labels (i128-lo 0) (i128-hi 0)
                                          (f64-val 0.0d0) (latency-ns 0))
  (with-utf8-foreign-slice (n-ptr n-len name)
    (with-header-pairs (lbl-ptr lbl-count labels)
      (%effect-metric-record-labeled
       runtime recorder-id n-ptr n-len kind-raw domain-raw lbl-ptr lbl-count
       i128-lo i128-hi (coerce f64-val 'double-float) latency-ns))))

(defun effect-metric-series-count (runtime recorder-id)
  (with-out-scalar (out-count 'mandrill-usize)
    (%effect-metric-series-count runtime recorder-id out-count)))

(defun effect-metric-snapshot-json (runtime recorder-id &optional (capacity 0))
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%effect-metric-snapshot-json runtime recorder-id out-ptr out-cap out-len))))

(defun effect-metric-recorder-destroy (runtime recorder-id)
  (%effect-metric-recorder-destroy runtime recorder-id))

(defun effect-config-store-create (runtime entries max-segments key-bytes)
  (with-out-scalar (out-id :uint64)
    (%effect-config-store-create runtime entries max-segments key-bytes out-id)))

(defun effect-config-store-set-json (runtime id path-segments json-str)
  (with-borrowed-slices (p-ptr p-count path-segments)
    (with-utf8-foreign-slice (j-ptr j-len json-str)
      (%effect-config-store-set-json runtime id p-ptr p-count j-ptr j-len))))

(defun effect-config-store-remove (runtime id path-segments)
  (with-borrowed-slices (p-ptr p-count path-segments)
    (%effect-config-store-remove runtime id p-ptr p-count)))

(defun effect-config-store-get (runtime id path-segments &key default-json (capacity 0))
  (with-borrowed-slices (p-ptr p-count path-segments)
    (with-utf8-foreign-slice (d-ptr d-len default-json)
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%effect-config-store-get
           runtime id p-ptr p-count d-ptr d-len out-ptr out-cap out-len))))))

(defun effect-config-store-destroy (runtime id)
  (%effect-config-store-destroy runtime id))

(defun effect-json-writer-begin-with-depth (runtime max-bytes max-depth)
  (with-out-scalar (out-id :uint64)
    (%effect-json-writer-begin-with-depth runtime max-bytes max-depth out-id)))

(defun effect-json-writer-field-u64 (runtime writer-id key value)
  (with-utf8-foreign-slice (k-ptr k-len key)
    (%effect-json-writer-field-u64 runtime writer-id k-ptr k-len value)))

(defun effect-json-writer-value-u64 (runtime writer-id value)
  (%effect-json-writer-value-u64 runtime writer-id value))

(defun effect-json-writer-value-number-token (runtime writer-id token)
  (with-utf8-foreign-slice (t-ptr t-len token)
    (%effect-json-writer-value-number-token runtime writer-id t-ptr t-len)))

(defun effect-json-parse-ex (runtime raw-json max-bytes max-depth error-mode
                             unknown-fields dup-fields &key (capacity 0))
  (with-utf8-foreign-slice (j-ptr j-len raw-json)
    (call-with-resizable-out-bytes capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-json-parse-ex
         runtime j-ptr j-len max-bytes max-depth error-mode unknown-fields dup-fields
         out-ptr out-cap out-len)))))

(defun effect-decimal-validate (runtime text &optional (capacity 0))
  (with-utf8-foreign-slice (t-ptr t-len text)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-decimal-validate runtime t-ptr t-len out-ptr out-cap out-len)))))

(defun effect-exact-number-compare (runtime a b max-digits)
  (with-foreign-slices ((a-ptr a-len a) (b-ptr b-len b))
    (with-out-scalar (out-ord :int32)
      (%effect-exact-number-compare runtime a-ptr a-len b-ptr b-len max-digits out-ord))))

(defun effect-exact-number-multiple-of (runtime val div max-digits)
  (with-foreign-slices ((v-ptr v-len val) (d-ptr d-len div))
    (multiple-value-bind (st flag)
        (with-out-scalar (out-bool :uint32)
          (%effect-exact-number-multiple-of runtime v-ptr v-len d-ptr d-len max-digits out-bool))
      (if (= st +mandrill-status-ok+)
          (values st (not (zerop flag)))
          (values st nil)))))

(defun effect-schema-export-json-schema (runtime kind-spec-json max-depth max-nodes max-defs
                                         &optional (capacity 0))
  (with-utf8-foreign-slice (s-ptr s-len kind-spec-json)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-schema-export-json-schema
         runtime s-ptr s-len max-depth max-nodes max-defs out-ptr out-cap out-len)))))

(defun effect-pattern-matches (runtime pattern text max-bytes max-depth max-steps)
  (with-foreign-slices ((p-ptr p-len pattern) (t-ptr t-len text))
    (multiple-value-bind (st flag)
        (with-out-scalar (out-bool :uint32)
          (%effect-pattern-matches runtime p-ptr p-len t-ptr t-len max-bytes max-depth max-steps out-bool))
      (if (= st +mandrill-status-ok+)
          (values st (not (zerop flag)))
          (values st nil)))))

(defun effect-frame-encode (runtime payload max-payload &optional (capacity 0))
  (with-bytes-foreign-slice (p-ptr p-len payload)
    (call-with-resizable-out-bytes capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-frame-encode runtime p-ptr p-len max-payload out-ptr out-cap out-len)))))

(defun effect-frame-decode (runtime bytes max-payload &optional (capacity 0))
  (with-bytes-foreign-slice (b-ptr b-len bytes)
    (call-with-resizable-out-bytes capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-frame-decode runtime b-ptr b-len max-payload out-ptr out-cap out-len)))))

(defun effect-ndjson-decode (runtime bytes max-line flags &optional (capacity 0))
  (with-bytes-foreign-slice (b-ptr b-len bytes)
    (call-with-resizable-out-bytes capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-ndjson-decode runtime b-ptr b-len max-line flags out-ptr out-cap out-len)))))

(defun effect-schema-binary-encode (runtime schema-spec schema-name schema-version
                                    json-bytes max-bytes &optional (capacity 0))
  (with-foreign-slices ((sp-ptr sp-len schema-spec :utf8)
                        (nm-ptr nm-len schema-name :utf8)
                        (js-ptr js-len json-bytes :bytes))
    (call-with-resizable-out-bytes capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-schema-binary-encode
         runtime sp-ptr sp-len nm-ptr nm-len schema-version js-ptr js-len max-bytes
         out-ptr out-cap out-len)))))

(defun effect-schema-binary-decode (runtime schema-spec schema-name schema-version
                                    bin-bytes max-bytes &optional (capacity 0))
  (with-foreign-slices ((sp-ptr sp-len schema-spec :utf8)
                        (nm-ptr nm-len schema-name :utf8)
                        (bn-ptr bn-len bin-bytes :bytes))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-schema-binary-decode
         runtime sp-ptr sp-len nm-ptr nm-len schema-version bn-ptr bn-len max-bytes
         out-ptr out-cap out-len)))))

(defun effect-schema-binary-roundtrip (runtime schema-spec schema-name schema-version
                                       json-bytes max-bytes &optional (capacity 0))
  (with-foreign-slices ((sp-ptr sp-len schema-spec :utf8)
                        (nm-ptr nm-len schema-name :utf8)
                        (js-ptr js-len json-bytes :bytes))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%effect-schema-binary-roundtrip
         runtime sp-ptr sp-len nm-ptr nm-len schema-version js-ptr js-len max-bytes
         out-ptr out-cap out-len)))))

(defun effect-primary-key-encode (runtime domain namespace segments &optional (capacity 0))
  "Encode a canonical stable key. Each element of SEGMENTS is `(:text str)`, `(:binary octets)`, or `(:unsigned u64)`."
  (let ((count (length segments)))
    (with-foreign-slices ((d-ptr d-len domain :utf8) (n-ptr n-len namespace :utf8))
      (if (zerop count)
          (call-with-resizable-out-bytes capacity
            (lambda (out-ptr out-cap out-len)
              (%effect-primary-key-encode
               runtime d-ptr d-len n-ptr n-len
               (cffi:null-pointer) (cffi:null-pointer) (cffi:null-pointer) 0
               out-ptr out-cap out-len)))
          (let ((acquired nil))
            (unwind-protect
                 (cffi:with-foreign-objects ((kinds :uint32 count)
                                             (slices '(:struct mandrill-borrowed-slice) count)
                                             (u64s :uint64 count))
                   (let ((idx 0))
                     (map nil
                          (lambda (seg)
                            (let ((tag (first seg))
                                  (val (second seg))
                                  (sl-ptr (cffi:mem-aptr slices '(:struct mandrill-borrowed-slice) idx)))
                              (ecase tag
                                (:text
                                 (setf (cffi:mem-aref kinds :uint32 idx) 0
                                       (cffi:mem-aref u64s :uint64 idx) 0)
                                 (let ((buf (alloc-borrowed-slice! sl-ptr val)))
                                   (when buf (push buf acquired))))
                                (:binary
                                 (setf (cffi:mem-aref kinds :uint32 idx) 1
                                       (cffi:mem-aref u64s :uint64 idx) 0)
                                 (let ((buf (alloc-borrowed-slice! sl-ptr val)))
                                   (when buf (push buf acquired))))
                                (:unsigned
                                 (setf (cffi:mem-aref kinds :uint32 idx) 2
                                       (cffi:mem-aref u64s :uint64 idx) val)
                                 (write-borrowed-slice! sl-ptr (cffi:null-pointer) 0)))
                              (incf idx)))
                          segments))
                   (call-with-resizable-out-bytes capacity
                     (lambda (out-ptr out-cap out-len)
                       (%effect-primary-key-encode
                        runtime d-ptr d-len n-ptr n-len
                        kinds slices u64s count out-ptr out-cap out-len))))
              (dolist (buf acquired) (release-scratch-buffer buf))))))))

(defun effect-primary-key-validate (runtime domain encoded-bytes)
  (with-foreign-slices ((d-ptr d-len domain :utf8) (e-ptr e-len encoded-bytes :bytes))
    (%effect-primary-key-validate runtime d-ptr d-len e-ptr e-len)))

;; Packed Binary Decoders (`frame_decode`/`ndjson_decode` & `pending_inspect`)

(defun unpack-byte-frames (octets)
  "Decode Rust's `[count:u32 LE][len:u32 LE][bytes]...` format into a list of octet vectors."
  (when (or (null octets) (zerop (length octets)))
    (return-from unpack-byte-frames nil))
  (let* ((total (length octets))
         (pos 0)
         (count (%read-u32-le-checked octets pos total)))
    (incf pos 4)
    (let ((frames
            (loop repeat count
                  for flen = (%read-u32-le-checked octets pos total)
                  do (incf pos 4)
                     (when (> (+ pos flen) total)
                       (error "Truncated packed frame payload: need ~D bytes at offset ~D (length ~D)"
                              flen pos total))
                  collect (let ((arr (make-array flen :element-type '(unsigned-byte 8))))
                            (replace arr octets :start2 pos :end2 (+ pos flen))
                            (incf pos flen)
                            arr))))
      (unless (= pos total)
        (error "Trailing bytes in packed byte frames at offset ~D (length ~D)" pos total))
      frames)))

(defun unpack-pending-http-request (octets)
  "Decode Rust's `http_transport_pending_inspect` binary format:
`[u32 method_len][method][u32 url_len][url][packed_headers][u32 body_len][body][u64 synth_req_id]`.
Returns `(values method url headers-alist body-octets synth-req-id)`."
  (let* ((total (length octets))
         (pos 0))
    (labels ((take-u32 ()
               (prog1 (%read-u32-le-checked octets pos total)
                 (incf pos 4)))
             (take-utf8 (n)
               (when (> (+ pos n) total)
                 (error "Truncated pending HTTP UTF-8 field: need ~D at ~D (len ~D)" n pos total))
               (prog1 (babel:octets-to-string octets :start pos :end (+ pos n) :encoding :utf-8)
                 (incf pos n)))
             (take-bytes (n)
               (when (> (+ pos n) total)
                 (error "Truncated pending HTTP byte field: need ~D at ~D (len ~D)" n pos total))
               (let ((arr (make-array n :element-type '(unsigned-byte 8))))
                 (replace arr octets :start2 pos :end2 (+ pos n))
                 (incf pos n)
                 arr)))
      (let* ((mlen (take-u32))
             (method (take-utf8 mlen))
             (ulen (take-u32))
             (url (take-utf8 ulen))
             (hdr-count (take-u32))
             (headers (loop repeat hdr-count
                            for klen = (take-u32)
                            for k = (take-utf8 klen)
                            for vlen = (take-u32)
                            for v = (take-utf8 vlen)
                            collect (cons k v)))
             (blen (take-u32))
             (body (take-bytes blen)))
        (when (> (+ pos 8) total)
          (error "Truncated pending HTTP synth_req_id at offset ~D (len ~D)" pos total))
        (let* ((lo (%read-u32-le-checked octets pos total))
               (hi (%read-u32-le-checked octets (+ pos 4) total))
               (synth-id (logior lo (ash hi 32))))
          (incf pos 8)
          (unless (= pos total)
            (error "Trailing bytes in pending HTTP inspect payload at ~D (len ~D)" pos total))
          (values method url headers body synth-id))))))
