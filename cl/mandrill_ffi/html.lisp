;;;; CFFI bindings for `crates/effect_html` (`HtmlSink`, atomic checkpoint/rollback,
;;;; out-of-order HTML5 DSD Suspense, and Datastar v1 SSE formatting).

(in-package #:mandrill-ffi)

;; Raw C-ABI Entrypoints (`c_api_web_html.rs`) --------------------------------

(def-rt-cfun "mandrill_html_sink_create" %html-sink-create
  ((runtime :pointer) (max-bytes mandrill-usize) (out-sink-id :pointer)))

(def-rt-cfun "mandrill_html_sink_open_tag" %html-sink-open-tag
  ((runtime :pointer) (sink-id :uint64) (tag-ptr :pointer) (tag-len mandrill-usize) (is-void :uint32)))

(def-rt-cfun "mandrill_html_sink_attr" %html-sink-attr
  ((runtime :pointer) (sink-id :uint64)
   (name-ptr :pointer) (name-len mandrill-usize) (val-ptr :pointer) (val-len mandrill-usize)))

(def-rt-cfun "mandrill_html_sink_bool_attr" %html-sink-bool-attr
  ((runtime :pointer) (sink-id :uint64) (name-ptr :pointer) (name-len mandrill-usize)))

(def-rt-cfun "mandrill_html_sink_url_attr" %html-sink-url-attr
  ((runtime :pointer) (sink-id :uint64)
   (name-ptr :pointer) (name-len mandrill-usize) (url-ptr :pointer) (url-len mandrill-usize)))

(def-rt-cfun "mandrill_html_sink_text" %html-sink-text
  ((runtime :pointer) (sink-id :uint64) (text-ptr :pointer) (text-len mandrill-usize)))

(def-rt-cfun "mandrill_html_sink_trusted" %html-sink-trusted
  ((runtime :pointer) (sink-id :uint64) (markup-ptr :pointer) (markup-len mandrill-usize)))

(def-rt-cfun "mandrill_html_sink_raw_script_json" %html-sink-raw-script-json
  ((runtime :pointer) (sink-id :uint64) (json-ptr :pointer) (json-len mandrill-usize)))

(def-rt-cfun "mandrill_html_sink_close_tag" %html-sink-close-tag
  ((runtime :pointer) (sink-id :uint64) (tag-ptr :pointer) (tag-len mandrill-usize)))

(def-rt-cfun "mandrill_html_sink_checkpoint" %html-sink-checkpoint
  ((runtime :pointer) (sink-id :uint64) (out-cp :pointer)))

(def-rt-cfun "mandrill_html_sink_rollback" %html-sink-rollback
  ((runtime :pointer) (sink-id :uint64) (cp :uint64)))

(def-rt-cfun "mandrill_html_sink_finish" %html-sink-finish
  ((runtime :pointer) (sink-id :uint64) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_html_sink_release" %html-sink-release
  ((runtime :pointer) (sink-id :uint64)))

(def-rt-cfun "mandrill_html_suspense_begin" %html-suspense-begin
  ((runtime :pointer) (boundary-count :uint32) (out-stream-id :pointer)))

(def-rt-cfun "mandrill_html_suspense_submit_slot" %html-suspense-submit-slot
  ((runtime :pointer) (stream-id :uint64) (op-id :uint64) (slot-index :uint32)
   (slot-name-ptr :pointer) (slot-name-len mandrill-usize)
   (delay-ms :uint64) (body-text-ptr :pointer) (body-text-len mandrill-usize)))

(def-rt-cfun "mandrill_html_suspense_finish" %html-suspense-finish
  ((runtime :pointer) (stream-id :uint64) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_html_http_suspense_begin" %html-http-suspense-begin
  ((runtime :pointer) (request-id :uint64)
   (prefix-sink-id :uint64) (suffix-sink-id :uint64) (boundary-count :uint32)))

(def-rt-cfun "mandrill_html_http_suspense_resolve_slot" %html-http-suspense-resolve-slot
  ((runtime :pointer) (request-id :uint64)
   (slot-name-ptr :pointer) (slot-name-len mandrill-usize)
   (chunk-sink-id :uint64) (out-finished :pointer)))

(def-rt-cfun "mandrill_html_http_suspense_abort" %html-http-suspense-abort
  ((runtime :pointer) (request-id :uint64)))

(def-rt-cfun "mandrill_html_datastar_patch_elements" %html-datastar-patch-elements
  ((runtime :pointer) (selector-ptr :pointer) (selector-len mandrill-usize)
   (mode :uint32) (sink-id :uint64) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_html_datastar_patch_signals" %html-datastar-patch-signals
  ((runtime :pointer) (json-ptr :pointer) (json-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; Public High-Level Wrappers -------------------------------------------------

(defun html-sink-create (runtime &optional (max-bytes 0))
  (with-out-scalar (out-id :uint64) (%html-sink-create runtime max-bytes out-id)))

(defun html-sink-open-tag (runtime sink-id tag &key (void-p nil))
  (with-utf8-foreign-slice (t-ptr t-len tag)
    (%html-sink-open-tag runtime sink-id t-ptr t-len (if void-p 1 0))))

(defun html-sink-attr (runtime sink-id name value)
  (with-foreign-slices ((n-ptr n-len name) (v-ptr v-len value))
    (%html-sink-attr runtime sink-id n-ptr n-len v-ptr v-len)))

(defun html-sink-bool-attr (runtime sink-id name)
  (with-utf8-foreign-slice (n-ptr n-len name)
    (%html-sink-bool-attr runtime sink-id n-ptr n-len)))

(defun html-sink-url-attr (runtime sink-id name url)
  (with-foreign-slices ((n-ptr n-len name) (u-ptr u-len url))
    (%html-sink-url-attr runtime sink-id n-ptr n-len u-ptr u-len)))

(defun html-sink-text (runtime sink-id text)
  (with-utf8-foreign-slice (t-ptr t-len text)
    (%html-sink-text runtime sink-id t-ptr t-len)))

(defun html-sink-trusted (runtime sink-id markup)
  "Emit explicitly attested trusted HTML markup into SINK-ID via `TrustedHtml::new`."
  (with-utf8-foreign-slice (m-ptr m-len markup)
    (%html-sink-trusted runtime sink-id m-ptr m-len)))

(defun html-sink-raw-script-json (runtime sink-id json-data)
  (with-bytes-foreign-slice (j-ptr j-len json-data)
    (%html-sink-raw-script-json runtime sink-id j-ptr j-len)))

(defun html-sink-close-tag (runtime sink-id tag)
  (with-utf8-foreign-slice (t-ptr t-len tag)
    (%html-sink-close-tag runtime sink-id t-ptr t-len)))

(defun html-sink-checkpoint (runtime sink-id)
  (with-out-scalar (out-cp :uint64) (%html-sink-checkpoint runtime sink-id out-cp)))

(defun html-sink-rollback (runtime sink-id checkpoint) (%html-sink-rollback runtime sink-id checkpoint))
(defun html-sink-release (runtime sink-id)             (%html-sink-release runtime sink-id))

(defun html-sink-finish (runtime sink-id &key (capacity 0) (as-octets nil))
  (call-with-resizable-out-decoded capacity (not as-octets)
    (lambda (out-ptr out-cap out-len) (%html-sink-finish runtime sink-id out-ptr out-cap out-len))))

(defun html-suspense-begin (runtime boundary-count)
  (with-out-scalar (out-id :uint64) (%html-suspense-begin runtime boundary-count out-id)))

(defun html-suspense-submit-slot (runtime stream-id op-id slot-index slot-name delay-ms body-text)
  (with-foreign-slices ((n-ptr n-len slot-name) (b-ptr b-len body-text))
    (%html-suspense-submit-slot runtime stream-id op-id slot-index n-ptr n-len delay-ms b-ptr b-len)))

(defun html-suspense-finish (runtime stream-id &optional (capacity 0))
  "Render all settled DSD Suspense slots via `HtmlSink` & `shadow_root` with two-phase sizing."
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%html-suspense-finish runtime stream-id out-ptr out-cap out-len))))

(defun html-http-suspense-begin (runtime request-id prefix-sink-id suffix-sink-id boundary-count)
  "Begin an HTTP-streamed out-of-order HTML5 DSD Suspense response on REQUEST-ID."
  (%html-http-suspense-begin runtime request-id prefix-sink-id suffix-sink-id boundary-count))

(defun html-http-suspense-resolve-slot (runtime request-id slot-name chunk-sink-id)
  "Resolve one slot on an HTTP-streamed HTML5 DSD Suspense response. Returns `(values status finished-p)`."
  (with-utf8-foreign-slice (s-ptr s-len slot-name)
    (multiple-value-bind (status finished)
        (with-out-scalar (out-fin :uint32)
          (%html-http-suspense-resolve-slot runtime request-id s-ptr s-len chunk-sink-id out-fin))
      (values status (and (= status +mandrill-status-ok+) (not (zerop finished)))))))

(defun html-http-suspense-abort (runtime request-id)
  "Abort an in-flight HTTP-streamed HTML5 DSD Suspense session on REQUEST-ID."
  (%html-http-suspense-abort runtime request-id))

(defun html-datastar-patch-elements (runtime selector mode sink-id &optional (capacity 0))
  "Format a Datastar v1 `datastar-patch-elements` SSE frame from SINK-ID with two-phase sizing."
  (with-utf8-foreign-slice (s-ptr s-len (or selector ""))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%html-datastar-patch-elements runtime s-ptr s-len mode sink-id out-ptr out-cap out-len)))))

(defun html-datastar-patch-signals (runtime json-data &optional (capacity 0))
  "Format a Datastar v1 `datastar-patch-signals` SSE frame from JSON-DATA with two-phase sizing."
  (with-bytes-foreign-slice (j-ptr j-len json-data)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%html-datastar-patch-signals runtime j-ptr j-len out-ptr out-cap out-len)))))

;; Phase R15 Full `crates/effect_html` C-ABI Bindings (25 new exports) --------

(def-rt-cfun "mandrill_html_runtime_configure" %html-runtime-configure
  ((runtime :pointer) (config :pointer)))

(def-rt-cfun "mandrill_html_runtime_stats" %html-runtime-stats
  ((runtime :pointer) (out-stats :pointer)))

(def-rt-cfun "mandrill_html_sink_write_comment" %html-sink-write-comment
  ((runtime :pointer) (sink-id :uint64) (body-ptr :pointer) (body-len mandrill-usize)))

(def-rt-cfun "mandrill_html_sink_write_raw_text" %html-sink-write-raw-text
  ((runtime :pointer) (sink-id :uint64)
   (tag-ptr :pointer) (tag-len mandrill-usize)
   (body-ptr :pointer) (body-len mandrill-usize)))

(def-rt-cfun "mandrill_html_sink_write_ld_json" %html-sink-write-ld-json
  ((runtime :pointer) (sink-id :uint64) (json-ptr :pointer) (json-len mandrill-usize)))

(def-rt-cfun "mandrill_html_sink_write_shadow_root" %html-sink-write-shadow-root
  ((runtime :pointer) (sink-id :uint64) (config :pointer) (inner-sink-id :uint64)))

(def-rt-cfun "mandrill_html_sink_stream_outlet" %html-sink-stream-outlet
  ((runtime :pointer) (sink-id :uint64)))

(def-rt-cfun "mandrill_html_sink_write_localized" %html-sink-write-localized
  ((runtime :pointer) (sink-id :uint64) (gen-id :uint64)
   (locale-ptr :pointer) (locale-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize)
   (args-ptr :pointer) (args-len mandrill-usize)))

(def-rt-cfun "mandrill_html_sink_write_ui_sdk_csp_meta" %html-sink-write-ui-sdk-csp-meta
  ((runtime :pointer) (sink-id :uint64) (nonce-ptr :pointer) (nonce-len mandrill-usize)))

(def-rt-cfun "mandrill_html_check_safe_url" %html-check-safe-url
  ((url-ptr :pointer) (url-len mandrill-usize) (out-is-safe :pointer)))

(def-rt-cfun "mandrill_html_is_url_attr" %html-is-url-attr
  ((name-ptr :pointer) (name-len mandrill-usize) (out-is-url-attr :pointer)))

(def-rt-cfun "mandrill_html_ui_sdk_component_count" %html-ui-sdk-component-count
  ((out-count :pointer)))

(def-rt-cfun "mandrill_html_ui_sdk_component_name" %html-ui-sdk-component-name
  ((index :uint32) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_html_suspense_begin_v2" %html-suspense-begin-v2
  ((runtime :pointer) (config :pointer) (out-stream-id :pointer)))

(def-rt-cfun "mandrill_html_suspense_submit_slot_v2" %html-suspense-submit-slot-v2
  ((runtime :pointer) (stream-id :uint64) (op-id :uint64) (slot :pointer)))

(def-rt-cfun "mandrill_html_suspense_abort" %html-suspense-abort
  ((runtime :pointer) (stream-id :uint64)))

(def-rt-cfun "mandrill_html_http_suspense_begin_v2" %html-http-suspense-begin-v2
  ((runtime :pointer) (request-id :uint64)
   (prefix-sink-id :uint64) (suffix-sink-id :uint64)
   (boundary-count :uint32) (config :pointer)))

(def-rt-cfun "mandrill_html_http_suspense_resolve_slot_v2" %html-http-suspense-resolve-slot-v2
  ((runtime :pointer) (request-id :uint64)
   (slot-name-ptr :pointer) (slot-name-len mandrill-usize)
   (chunk-sink-id :uint64) (fault-kind :uint32) (out-finished :pointer)))

(def-rt-cfun "mandrill_html_progressive_begin" %html-progressive-begin
  ((runtime :pointer) (request-id :uint64) (shell-sink-id :uint64) (out-stream-id :pointer)))

(def-rt-cfun "mandrill_html_progressive_emit_outlet" %html-progressive-emit-outlet
  ((runtime :pointer) (stream-id :uint64) (chunk-sink-id :uint64)))

(def-rt-cfun "mandrill_html_progressive_finish" %html-progressive-finish
  ((runtime :pointer) (stream-id :uint64)))

(def-rt-cfun "mandrill_html_progressive_abort" %html-progressive-abort
  ((runtime :pointer) (stream-id :uint64)))

(def-rt-cfun "mandrill_html_datastar_patch_elements_v2" %html-datastar-patch-elements-v2
  ((runtime :pointer) (options :pointer) (sink-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_html_datastar_patch_signals_v2" %html-datastar-patch-signals-v2
  ((runtime :pointer) (json-ptr :pointer) (json-len mandrill-usize)
   (only-if-missing :uint32)
   (event-id-ptr :pointer) (event-id-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_html_datastar_remove_elements" %html-datastar-remove-elements
  ((runtime :pointer)
   (selector-ptr :pointer) (selector-len mandrill-usize)
   (event-id-ptr :pointer) (event-id-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; CL Mirror Structs (Phase R15) ----------------------------------------------

(defstruct html-runtime-config
  (max-concurrent-streams      4     :type (unsigned-byte 32))
  (max-concurrent-suspense     2     :type (unsigned-byte 32))
  (max-boundaries-per-suspense 4     :type (unsigned-byte 32))
  (max-prefix-bytes            16384 :type (unsigned-byte 32))
  (max-suffix-bytes            4096  :type (unsigned-byte 32))
  (max-chunk-bytes             65536 :type (unsigned-byte 32))
  (max-sse-frame-bytes         16384 :type (unsigned-byte 32))
  (panic-message-bytes         256   :type (unsigned-byte 32)))

(defstruct html-runtime-stats
  (configured                    0 :type (unsigned-byte 32))
  (required-alignment            0 :type (unsigned-byte 32))
  (total-partition-bytes         0 :type (unsigned-byte 64))
  (suspense-run-frames           0 :type (unsigned-byte 64))
  (chunk-pool-capacity           0 :type (unsigned-byte 64))
  (chunk-pool-active             0 :type (unsigned-byte 64))
  (chunk-pool-high-water         0 :type (unsigned-byte 64))
  (suspense-lanes-capacity       0 :type (unsigned-byte 64))
  (suspense-lanes-active         0 :type (unsigned-byte 64))
  (active-progressive-streams    0 :type (unsigned-byte 64))
  (active-suspense-sessions      0 :type (unsigned-byte 64))
  (active-http-suspense-sessions 0 :type (unsigned-byte 64)))

(defstruct html-suspense-config
  (shadow-mode     +mandrill-shadow-root-open+ :type (unsigned-byte 32))
  (delegates-focus nil)
  (clonable        nil)
  (serializable    nil)
  (timeout-ms      0 :type (unsigned-byte 64))
  (max-boundaries  0 :type (unsigned-byte 32)))

(defstruct html-suspense-slot-v2
  (slot-index     0  :type (unsigned-byte 32))
  (fault-kind     +mandrill-html-slot-fault-ok+ :type (unsigned-byte 32))
  (delay-ms       0  :type (unsigned-byte 64))
  (timeout-ms     0  :type (unsigned-byte 64))
  (slot-name      "" :type string)
  (ok-markup      "" :type string)
  (err-markup     "" :type string)
  (timeout-markup "" :type string))

(defstruct datastar-patch-options
  (mode                +mandrill-datastar-outer+ :type (unsigned-byte 32))
  (use-view-transition nil)
  (only-if-missing     nil)
  (selector            "" :type string)
  (event-id            "" :type string)
  (if-missing-policy   "" :type string))

(defun %fill-html-suspense-config! (ptr cfg)
  (set-foreign-slots! ptr mandrill-html-suspense-config
    (shadow-mode     (html-suspense-config-shadow-mode cfg))
    (delegates-focus (if (html-suspense-config-delegates-focus cfg) 1 0))
    (clonable        (if (html-suspense-config-clonable cfg) 1 0))
    (serializable    (if (html-suspense-config-serializable cfg) 1 0))
    (timeout-ms      (html-suspense-config-timeout-ms cfg))
    (max-boundaries  (html-suspense-config-max-boundaries cfg))
    (pad             0)))

;; Public High-Level Wrappers (Phase R15) -------------------------------------

(defun html-runtime-configure (runtime config)
  "Configure and prepare `effect_html::runtime::HtmlRuntime` inside `REGION_HTML`."
  (cffi:with-foreign-object (raw '(:struct mandrill-html-runtime-config))
    (set-foreign-slots! raw mandrill-html-runtime-config
      (max-concurrent-streams      (html-runtime-config-max-concurrent-streams config))
      (max-concurrent-suspense     (html-runtime-config-max-concurrent-suspense config))
      (max-boundaries-per-suspense (html-runtime-config-max-boundaries-per-suspense config))
      (max-prefix-bytes            (html-runtime-config-max-prefix-bytes config))
      (max-suffix-bytes            (html-runtime-config-max-suffix-bytes config))
      (max-chunk-bytes             (html-runtime-config-max-chunk-bytes config))
      (max-sse-frame-bytes         (html-runtime-config-max-sse-frame-bytes config))
      (panic-message-bytes         (html-runtime-config-panic-message-bytes config)))
    (%html-runtime-configure runtime raw)))

(defun html-runtime-stats (runtime)
  "Snapshot live `HtmlRuntimeStats`. Returns `(values status stats-or-nil)`."
  (cffi:with-foreign-object (raw '(:struct mandrill-html-runtime-stats))
    (let ((st (%html-runtime-stats runtime raw)))
      (if (= st +mandrill-status-ok+)
          (cffi:with-foreign-slots ((configured required-alignment total-partition-bytes
                                     suspense-run-frames chunk-pool-capacity chunk-pool-active
                                     chunk-pool-high-water suspense-lanes-capacity suspense-lanes-active
                                     active-progressive-streams active-suspense-sessions
                                     active-http-suspense-sessions)
                                    raw (:struct mandrill-html-runtime-stats))
            (values st (make-html-runtime-stats
                        :configured configured
                        :required-alignment required-alignment
                        :total-partition-bytes total-partition-bytes
                        :suspense-run-frames suspense-run-frames
                        :chunk-pool-capacity chunk-pool-capacity
                        :chunk-pool-active chunk-pool-active
                        :chunk-pool-high-water chunk-pool-high-water
                        :suspense-lanes-capacity suspense-lanes-capacity
                        :suspense-lanes-active suspense-lanes-active
                        :active-progressive-streams active-progressive-streams
                        :active-suspense-sessions active-suspense-sessions
                        :active-http-suspense-sessions active-http-suspense-sessions)))
          (values st nil)))))

(defun html-sink-write-comment (runtime sink-id body)
  (with-utf8-foreign-slice (b-ptr b-len (or body ""))
    (%html-sink-write-comment runtime sink-id b-ptr b-len)))

(defun html-sink-write-raw-text (runtime sink-id tag body)
  (with-foreign-slices ((t-ptr t-len tag) (b-ptr b-len (or body "")))
    (%html-sink-write-raw-text runtime sink-id t-ptr t-len b-ptr b-len)))

(defun html-sink-write-ld-json (runtime sink-id json-data)
  (with-bytes-foreign-slice (j-ptr j-len json-data)
    (%html-sink-write-ld-json runtime sink-id j-ptr j-len)))

(defun html-sink-write-shadow-root (runtime sink-id config inner-sink-id)
  (cffi:with-foreign-object (raw '(:struct mandrill-html-suspense-config))
    (%fill-html-suspense-config! raw config)
    (%html-sink-write-shadow-root runtime sink-id raw inner-sink-id)))

(defun html-sink-stream-outlet (runtime sink-id)
  (%html-sink-stream-outlet runtime sink-id))

(defun html-sink-write-localized (runtime sink-id gen-id locale key &optional args)
  (with-foreign-slices ((l-ptr l-len (or locale "")) (k-ptr k-len (or key "")))
    (with-header-pairs (a-ptr a-len args)
      (%html-sink-write-localized runtime sink-id gen-id l-ptr l-len k-ptr k-len a-ptr a-len))))

(defun html-sink-write-ui-sdk-csp-meta (runtime sink-id &optional (nonce ""))
  (with-utf8-foreign-slice (n-ptr n-len (or nonce ""))
    (%html-sink-write-ui-sdk-csp-meta runtime sink-id n-ptr n-len)))

(defun html-check-safe-url (url)
  "Check URL safety via `effect_html::security::is_safe_url_bytes`. Returns `(values status safe-p)`."
  (with-bytes-foreign-slice (u-ptr u-len (or url ""))
    (multiple-value-bind (st val)
        (with-out-scalar (out-safe :uint32)
          (%html-check-safe-url u-ptr u-len out-safe))
      (values st (and (= st +mandrill-status-ok+) (not (zerop val)))))))

(defun html-is-url-attr (name)
  "Check URL-bearing attribute name via `effect_html::attrs::is_url_attr_name`. Returns `(values status url-attr-p)`."
  (with-utf8-foreign-slice (n-ptr n-len (or name ""))
    (multiple-value-bind (st val)
        (with-out-scalar (out-url :uint32)
          (%html-is-url-attr n-ptr n-len out-url))
      (values st (and (= st +mandrill-status-ok+) (not (zerop val)))))))

(defun html-ui-sdk-component-count ()
  "Return `(values status count)` for the 34 `@ui-sdk/web` components in `effect_html::ui_sdk`."
  (with-out-scalar (out-cnt :uint32)
    (%html-ui-sdk-component-count out-cnt)))

(defun html-ui-sdk-component-name (index &optional (capacity 64))
  "Return `(values status name)` for component `INDEX` (`0..34`) in `effect_html::ui_sdk`."
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%html-ui-sdk-component-name index out-ptr out-cap out-len))))

(defun html-suspense-begin-v2 (runtime config)
  (cffi:with-foreign-object (raw '(:struct mandrill-html-suspense-config))
    (%fill-html-suspense-config! raw config)
    (with-out-scalar (out-id :uint64)
      (%html-suspense-begin-v2 runtime raw out-id))))

(defun html-suspense-submit-slot-v2 (runtime stream-id op-id slot)
  (with-foreign-slices ((n-ptr n-len (or (html-suspense-slot-v2-slot-name slot) ""))
                        (ok-ptr ok-len (or (html-suspense-slot-v2-ok-markup slot) ""))
                        (er-ptr er-len (or (html-suspense-slot-v2-err-markup slot) ""))
                        (to-ptr to-len (or (html-suspense-slot-v2-timeout-markup slot) "")))
    (cffi:with-foreign-object (raw '(:struct mandrill-html-suspense-slot-v2))
      (set-foreign-slots! raw mandrill-html-suspense-slot-v2
        (slot-index (html-suspense-slot-v2-slot-index slot))
        (fault-kind (html-suspense-slot-v2-fault-kind slot))
        (delay-ms   (html-suspense-slot-v2-delay-ms slot))
        (timeout-ms (html-suspense-slot-v2-timeout-ms slot))
        (:slice slot-name n-ptr n-len)
        (:slice ok-markup ok-ptr ok-len)
        (:slice err-markup er-ptr er-len)
        (:slice timeout-markup to-ptr to-len))
      (%html-suspense-submit-slot-v2 runtime stream-id op-id raw))))

(defun html-suspense-abort (runtime stream-id)
  (%html-suspense-abort runtime stream-id))

(defun html-http-suspense-begin-v2 (runtime request-id prefix-sink-id suffix-sink-id boundary-count config)
  (cffi:with-foreign-object (raw '(:struct mandrill-html-suspense-config))
    (%fill-html-suspense-config! raw config)
    (%html-http-suspense-begin-v2 runtime request-id prefix-sink-id suffix-sink-id boundary-count raw)))

(defun html-http-suspense-resolve-slot-v2 (runtime request-id slot-name chunk-sink-id fault-kind)
  "Resolve one V2 HTTP Suspense slot with explicit `FAULT-KIND`. Returns `(values status finished-p)`."
  (with-utf8-foreign-slice (s-ptr s-len slot-name)
    (multiple-value-bind (status finished)
        (with-out-scalar (out-fin :uint32)
          (%html-http-suspense-resolve-slot-v2 runtime request-id s-ptr s-len chunk-sink-id fault-kind out-fin))
      (values status (and (= status +mandrill-status-ok+) (not (zerop finished)))))))

(defun html-progressive-begin (runtime request-id shell-sink-id)
  (with-out-scalar (out-id :uint64)
    (%html-progressive-begin runtime request-id shell-sink-id out-id)))

(defun html-progressive-emit-outlet (runtime stream-id chunk-sink-id)
  (%html-progressive-emit-outlet runtime stream-id chunk-sink-id))

(defun html-progressive-finish (runtime stream-id)
  (%html-progressive-finish runtime stream-id))

(defun html-progressive-abort (runtime stream-id)
  (%html-progressive-abort runtime stream-id))

(defun html-datastar-patch-elements-v2 (runtime options sink-id &optional (capacity 0))
  (with-foreign-slices ((sel-ptr sel-len (or (datastar-patch-options-selector options) ""))
                        (eid-ptr eid-len (or (datastar-patch-options-event-id options) ""))
                        (imp-ptr imp-len (or (datastar-patch-options-if-missing-policy options) "")))
    (cffi:with-foreign-object (raw '(:struct mandrill-datastar-patch-options))
      (set-foreign-slots! raw mandrill-datastar-patch-options
        (mode                (datastar-patch-options-mode options))
        (use-view-transition (if (datastar-patch-options-use-view-transition options) 1 0))
        (only-if-missing     (if (datastar-patch-options-only-if-missing options) 1 0))
        (pad                 0)
        (:slice selector sel-ptr sel-len)
        (:slice event-id eid-ptr eid-len)
        (:slice if-missing-policy imp-ptr imp-len))
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%html-datastar-patch-elements-v2 runtime raw sink-id out-ptr out-cap out-len))))))

(defun html-datastar-patch-signals-v2 (runtime json-data &key (only-if-missing nil) (event-id "") (capacity 0))
  (with-bytes-foreign-slice (j-ptr j-len json-data)
    (with-utf8-foreign-slice (e-ptr e-len (or event-id ""))
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%html-datastar-patch-signals-v2 runtime j-ptr j-len (if only-if-missing 1 0)
                                           e-ptr e-len out-ptr out-cap out-len))))))

(defun html-datastar-remove-elements (runtime selector &key (event-id "") (capacity 0))
  (with-foreign-slices ((s-ptr s-len (or selector ""))
                        (e-ptr e-len (or event-id "")))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%html-datastar-remove-elements runtime s-ptr s-len e-ptr e-len out-ptr out-cap out-len)))))

;; Capability-Typed `effect_html::builder::HtmlBuilder<CAPS>` Bindings --------

(defconstant +mandrill-html-cap-none+     0)
(defconstant +mandrill-html-cap-nonce+    1)
(defconstant +mandrill-html-cap-locale+   2)
(defconstant +mandrill-html-cap-csrf+     4)
(defconstant +mandrill-html-cap-datastar+ 8)
(defconstant +mandrill-html-cap-all+      15)

(def-rt-cfun "mandrill_html_builder_check_caps" %html-builder-check-caps
  ((caps :uint32) (required-caps :uint32) (out-allowed :pointer)))

(def-rt-cfun "mandrill_html_builder_inert_text" %html-builder-inert-text
  ((runtime :pointer) (sink-id :uint64) (text-ptr :pointer) (text-len mandrill-usize)))

(def-rt-cfun "mandrill_html_builder_csp_nonce_meta" %html-builder-csp-nonce-meta
  ((runtime :pointer) (sink-id :uint64) (caps :uint32)
   (nonce-ptr :pointer) (nonce-len mandrill-usize)))

(def-rt-cfun "mandrill_html_builder_script_src" %html-builder-script-src
  ((runtime :pointer) (sink-id :uint64) (caps :uint32)
   (nonce-ptr :pointer) (nonce-len mandrill-usize)
   (src-ptr :pointer) (src-len mandrill-usize)
   (is-module :uint32) (defer :uint32)))

(def-rt-cfun "mandrill_html_builder_inline_script" %html-builder-inline-script
  ((runtime :pointer) (sink-id :uint64) (caps :uint32)
   (nonce-ptr :pointer) (nonce-len mandrill-usize)
   (code-ptr :pointer) (code-len mandrill-usize)))

(def-rt-cfun "mandrill_html_builder_inline_style" %html-builder-inline-style
  ((runtime :pointer) (sink-id :uint64) (caps :uint32)
   (nonce-ptr :pointer) (nonce-len mandrill-usize)
   (css-ptr :pointer) (css-len mandrill-usize)))

(def-rt-cfun "mandrill_html_builder_csrf_hidden_input" %html-builder-csrf-hidden-input
  ((runtime :pointer) (sink-id :uint64) (caps :uint32)
   (field-name-ptr :pointer) (field-name-len mandrill-usize)
   (token-ptr :pointer) (token-len mandrill-usize)))

(def-rt-cfun "mandrill_html_builder_write_locale" %html-builder-write-locale
  ((runtime :pointer) (sink-id :uint64) (caps :uint32)
   (locale-ptr :pointer) (locale-len mandrill-usize)))

(def-rt-cfun "mandrill_html_builder_datastar_on" %html-builder-datastar-on
  ((runtime :pointer) (sink-id :uint64) (caps :uint32)
   (event-ptr :pointer) (event-len mandrill-usize)
   (expr-ptr :pointer) (expr-len mandrill-usize)))

(def-rt-cfun "mandrill_html_builder_datastar_bind" %html-builder-datastar-bind
  ((runtime :pointer) (sink-id :uint64) (caps :uint32)
   (signal-ptr :pointer) (signal-len mandrill-usize)))

(def-rt-cfun "mandrill_html_builder_datastar_signals" %html-builder-datastar-signals
  ((runtime :pointer) (sink-id :uint64) (caps :uint32)
   (json-ptr :pointer) (json-len mandrill-usize)))

(defun html-builder-check-caps (caps required-caps)
  "Check `HtmlBuilder<CAPS>` subset/narrowing (`REQUIRED-CAPS ⊆ CAPS`). Returns `(values status allowed-p)`."
  (multiple-value-bind (st val)
      (with-out-scalar (out-allowed :uint32)
        (%html-builder-check-caps caps required-caps out-allowed))
    (values st (and (= st +mandrill-status-ok+) (not (zerop val))))))

(defun html-builder-inert-text (runtime sink-id text)
  "Write escaped inert text into SINK-ID via `effect_html::builder::inert_html()`."
  (with-utf8-foreign-slice (t-ptr t-len (or text ""))
    (%html-builder-inert-text runtime sink-id t-ptr t-len)))

(defun html-builder-csp-nonce-meta (runtime sink-id caps nonce)
  "Render `HtmlBuilder<HTML_CAP_NONCE>::csp_nonce_meta()` into SINK-ID."
  (with-utf8-foreign-slice (n-ptr n-len (or nonce ""))
    (%html-builder-csp-nonce-meta runtime sink-id caps n-ptr n-len)))

(defun html-builder-script-src (runtime sink-id caps nonce src &key (module-p nil) (defer-p nil))
  "Render `HtmlBuilder<HTML_CAP_NONCE>::script_src()` into SINK-ID."
  (with-foreign-slices ((n-ptr n-len (or nonce ""))
                        (s-ptr s-len (or src "")))
    (%html-builder-script-src runtime sink-id caps n-ptr n-len s-ptr s-len
                              (if module-p 1 0) (if defer-p 1 0))))

(defun html-builder-inline-script (runtime sink-id caps nonce code)
  "Render `HtmlBuilder<HTML_CAP_NONCE>::inline_script()` into SINK-ID."
  (with-foreign-slices ((n-ptr n-len (or nonce ""))
                        (c-ptr c-len (or code "")))
    (%html-builder-inline-script runtime sink-id caps n-ptr n-len c-ptr c-len)))

(defun html-builder-inline-style (runtime sink-id caps nonce css)
  "Render `HtmlBuilder<HTML_CAP_NONCE>::inline_style()` into SINK-ID."
  (with-foreign-slices ((n-ptr n-len (or nonce ""))
                        (c-ptr c-len (or css "")))
    (%html-builder-inline-style runtime sink-id caps n-ptr n-len c-ptr c-len)))

(defun html-builder-csrf-hidden-input (runtime sink-id caps field-name token)
  "Render `HtmlBuilder<HTML_CAP_CSRF>::csrf_hidden_input()` into SINK-ID."
  (with-foreign-slices ((f-ptr f-len (or field-name ""))
                        (t-ptr t-len (or token "")))
    (%html-builder-csrf-hidden-input runtime sink-id caps f-ptr f-len t-ptr t-len)))

(defun html-builder-write-locale (runtime sink-id caps locale)
  "Write escaped `HtmlBuilder<HTML_CAP_LOCALE>::locale()` into SINK-ID."
  (with-utf8-foreign-slice (l-ptr l-len (or locale ""))
    (%html-builder-write-locale runtime sink-id caps l-ptr l-len)))

(defun html-builder-datastar-on (runtime sink-id caps event expr)
  "Emit `HtmlBuilder<HTML_CAP_DATASTAR>::datastar_on(event, expr)` onto the open tag of SINK-ID."
  (with-foreign-slices ((e-ptr e-len (or event ""))
                        (x-ptr x-len (or expr "")))
    (%html-builder-datastar-on runtime sink-id caps e-ptr e-len x-ptr x-len)))

(defun html-builder-datastar-bind (runtime sink-id caps signal)
  "Emit `HtmlBuilder<HTML_CAP_DATASTAR>::datastar_bind(signal)` onto the open tag of SINK-ID."
  (with-utf8-foreign-slice (s-ptr s-len (or signal ""))
    (%html-builder-datastar-bind runtime sink-id caps s-ptr s-len)))

(defun html-builder-datastar-signals (runtime sink-id caps json)
  "Emit `HtmlBuilder<HTML_CAP_DATASTAR>::datastar_signals(json)` onto the open tag of SINK-ID."
  (with-utf8-foreign-slice (j-ptr j-len (or json ""))
    (%html-builder-datastar-signals runtime sink-id caps j-ptr j-len)))
