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
