;;;; cl/effect_html/types.lisp
;;;;
;;;; Core Coalton 0.2 types and runtime operations backed strictly by Rust
;;;; `crates/effect_html` via `mandrill-ffi:html-*`: scoped regional `HtmlSink`,
;;;; typed tag/attr/text/trusted/script-json/checkpoint ops, out-of-order HTML5
;;;; DSD Suspense (standalone and HTTP-streamed), and Datastar v1 SSE
;;;; (`effect:JsonEncode` + Rust `JsonWriter`).

(in-package #:effect-html)

;; Typed HTML errors -----------------------------------------------------------

(eff:def-status-error HtmlError (:unexpected HtmlUnexpectedStatus
                                 :to-status html-error->status)
  (ffi:+mandrill-status-invalid-arg+        HtmlInvalidArg)
  (ffi:+mandrill-status-memory-underbudget+ HtmlMemoryUnderbudget)
  (ffi:+mandrill-status-no-slot+            HtmlNoSlot)
  (ffi:+mandrill-status-closed+             HtmlClosed)
  (ffi:+mandrill-status-not-found+          HtmlNotFound)
  (ffi:+mandrill-status-conflict+           HtmlConflict)
  (ffi:+mandrill-status-protocol-error+     HtmlProtocolError)
  (ffi:+mandrill-status-subsystem-disabled+ HtmlSubsystemDisabled)
  (cl:nil                                   HtmlJsonEncodeError)
  (ffi:+mandrill-status-internal-defect+    HtmlInternalDefect))

;; Datastar v1 patch mode ------------------------------------------------------

(eff:def-enum DatastarMode (:prefix datastar-mode
                            :code-type :u32
                            :sql cl:nil
                            :html cl:nil)
  (DatastarOuter   :outer   :code ffi:+mandrill-datastar-outer+)
  (DatastarInner   :inner   :code ffi:+mandrill-datastar-inner+)
  (DatastarReplace :replace :code ffi:+mandrill-datastar-replace+)
  (DatastarPrepend :prepend :code ffi:+mandrill-datastar-prepend+)
  (DatastarAppend  :append  :code ffi:+mandrill-datastar-append+)
  (DatastarBefore  :before  :code ffi:+mandrill-datastar-before+)
  (DatastarAfter   :after   :code ffi:+mandrill-datastar-after+)
  (DatastarRemove  :remove  :code ffi:+mandrill-datastar-remove+))

;; Scoped `HtmlSink`, `SuspenseHandle`, `SuspenseDocument`, & `SuspenseSlot` ---

(eff:def-record HtmlSink (:prefix html)
  (:sink-rt        eff:RuntimeHandle :accessor %html-sink-rt)
  (:sink-id        :u64              :accessor html-sink-id)
  (:sink-released  (eff:Ref :bool)   :accessor %html-sink-released))

(eff:def-record SuspenseHandle ()
  (:suspense-rt             eff:RuntimeHandle :accessor %suspense-rt)
  (:suspense-stream-id      :u64              :accessor suspense-stream-id)
  (:suspense-boundary-count :u32              :accessor suspense-boundary-count))

(eff:def-record (SuspenseDocument :r) ()
  (:suspense-prefix (HtmlSink -> (eff:Effect :r HtmlError Unit))
                    :accessor suspense-document-prefix)
  (:suspense-suffix (HtmlSink -> (eff:Effect :r HtmlError Unit))
                    :accessor suspense-document-suffix)
  (:suspense-slots  (List (Tuple String (HtmlSink -> (eff:Effect :r HtmlError Unit))))
                    :accessor suspense-document-slots))

(eff:def-record SuspenseSlot ()
  (:slot-name     :string :accessor suspense-slot-name)
  (:slot-delay-ms :u64    :accessor suspense-slot-delay-ms)
  (:slot-body     :string :accessor suspense-slot-body))

(coalton-toplevel

  (define (%map-json-runtime-error err)
    (match err
      ((eff:RtMemoryUnderbudget msg) (HtmlMemoryUnderbudget msg))
      ((eff:RtInvalidArg msg)        (HtmlInvalidArg msg))
      ((eff:RtSubsystemDisabled msg) (HtmlSubsystemDisabled msg))
      (_                             (HtmlJsonEncodeError (eff:runtime-error-message err)))))

  (declare html-then ((eff:Effect :r HtmlError Unit) * (Void -> (eff:Effect :r HtmlError :a)) -> (eff:Effect :r HtmlError :a)))
  (define (html-then first-eff next-thunk)
    (eff:eff-flat-map first-eff (fn (_) (next-thunk)))))

;; Low-level Rust `HtmlSink` operations ----------------------------------------

(cl:macrolet
    ((def-sink-status-ops (cl:&rest specs)
       `(cl:progn
          ,@(cl:mapcar
             (cl:lambda (spec)
               (cl:destructuring-bind (fn-name params lisp-expr) spec
                 (cl:let ((ctx-str (cl:string-downcase (cl:symbol-name fn-name))))
                   `(eff:def-ffi-effect ,fn-name ((sink HtmlSink) ,@params -> :unit)
                      :from-handle (sink .sink-rt)
                      :err HtmlError :err-fn html-error-from-status
                      :ctx ,ctx-str :status cl:t
                      :let-binds ((sid (.sink-id sink)))
                      :lisp ,lisp-expr))))
             specs))))
  (def-sink-status-ops
    (html-sink-open-tag        ((tag :string) (is-void :bool))
                               (ffi:html-sink-open-tag rt-raw sid tag :void-p is-void))
    (html-sink-attr            ((name :string) (val :string))
                               (ffi:html-sink-attr rt-raw sid name val))
    (html-sink-bool-attr       ((name :string))
                               (ffi:html-sink-bool-attr rt-raw sid name))
    (html-sink-url-attr        ((name :string) (url :string))
                               (ffi:html-sink-url-attr rt-raw sid name url))
    (html-sink-text            ((text :string))
                               (ffi:html-sink-text rt-raw sid text))
    ;; Strictly for explicitly attested Rust-sanitized markup (e.g., `cms-sanitize-html`).
    (html-sink-trusted         ((markup :string))
                               (ffi:html-sink-trusted rt-raw sid markup))
    (html-sink-raw-script-json ((json-str :string))
                               (ffi:html-sink-raw-script-json rt-raw sid json-str))
    (html-sink-close-tag       ((tag :string))
                               (ffi:html-sink-close-tag rt-raw sid tag))
    (html-sink-rollback        ((checkpoint :u64))
                               (ffi:html-sink-rollback rt-raw sid checkpoint))))

(eff:def-ffi-effect html-sink-checkpoint ((sink HtmlSink) -> :u64)
  :from-handle (sink .sink-rt)
  :err HtmlError :err-fn html-error-from-status
  :ctx "html-sink-checkpoint"
  :let-binds ((sid (.sink-id sink)))
  :lisp (ffi:html-sink-checkpoint rt-raw sid))

(coalton-toplevel
  (declare html-doctype (HtmlSink -> (eff:Effect :r HtmlError Unit)))
  (define (html-doctype sink)
    "Emit the HTML5 document type declaration through the attested static sink."
    (html-sink-trusted sink "<!DOCTYPE html>")))

;; `HtmlText` typeclass for safe escaped dynamic text --------------------------

(coalton-toplevel

  (define-class (HtmlText :a)
    (html-text-value (HtmlSink * :a -> (eff:Effect :r HtmlError Unit))))

  (define-instance (HtmlText String)  (define (html-text-value sink s) (html-sink-text sink s)))
  (define-instance (HtmlText Unit)    (define (html-text-value _ _)    (eff:eff-unit)))
  (define-instance (HtmlText Boolean) (define (html-text-value sink b) (html-sink-text sink (if b "true" "false"))))

  (define-instance (HtmlText :a => HtmlText (Optional :a))
    (define (html-text-value sink opt)
      (match opt
        ((None)   (eff:eff-unit))
        ((Some v) (html-text-value sink v))))))

(cl:macrolet
    ((def-int-html-text (cl:&rest types)
       `(coalton-toplevel
          ,@(cl:mapcar
             (cl:lambda (ty)
               `(define-instance (HtmlText ,ty)
                  (define (html-text-value sink n)
                    (html-sink-text sink (lisp (-> String) (n) (cl:format cl:nil "~D" n))))))
             types))))
  (def-int-html-text I64 I32 U64 U32 UFix IFix Integer))

;; Safe `<script type="application/json">` via Rust `JsonWriter` ---------------

(coalton-toplevel

  (declare %encode-json-on (eff:JsonEncode :a => eff:RuntimeHandle * :a -> (eff:Effect :r HtmlError String)))
  (define (%encode-json-on rt-h value)
    "Serialize `value` via Rust regional `JsonWriter` deriving exact per-slot capacity from verified `R`."
    (let ((rt-raw (eff:runtime-handle-raw rt-h)))
      (eff:eff-map-error
       %map-json-runtime-error
       (do
         (wid <- (eff:from-ffi-rt eff:runtime-error-from-status rt-raw "json-writer-begin"
                   (fn () (lisp (-> (Result I32 U64)) (rt-raw)
                            (rt:ffi-result (rt:ffi-json-writer-begin rt-raw))))))
         (eff:eff-ensuring
          (do
            (eff:json-write-into (eff:JsonWriter rt-h wid) value)
            (eff:from-ffi-rt eff:runtime-error-from-status rt-raw "json-writer-finish"
              (fn () (lisp (-> (Result I32 String)) (rt-raw wid)
                       (rt:ffi-result (rt:ffi-json-writer-finish rt-raw wid))))))
          (eff:eff-sync (fn () (lisp (-> Unit) (rt-raw wid)
                                 (cl:progn (rt:ffi-json-writer-release rt-raw wid) rt:*coalton-unit*)))))))))

  (declare html-emit-script-json
           (eff:JsonEncode :a => HtmlSink * (Optional String) * (Optional String) * :a -> (eff:Effect :r HtmlError Unit)))
  (define (html-emit-script-json sink id-opt nonce-opt value)
    "Serialize `value` via Rust regional `JsonWriter` (sized from verified `R`)
     and emit a safe `<script type=\"application/json\">` element into `sink`.
     Empty `:nonce` values are omitted automatically."
    (do
      (encoded <- (%encode-json-on (.sink-rt sink) value))
      (html-sink-open-tag sink "script" False)
      (html-sink-attr sink "type" "application/json")
      (match id-opt
        ((None)        (eff:eff-unit))
        ((Some id-str) (html-sink-attr sink "id" id-str)))
      (match nonce-opt
        ((None)           (eff:eff-unit))
        ((Some nonce-str)
         (if (eff:str-empty? nonce-str)
             (eff:eff-unit)
             (html-sink-attr sink "nonce" nonce-str))))
      (html-sink-raw-script-json sink encoded)
      (html-sink-close-tag sink "script")))

  ;; Scoped `with-html-sink` & `render-html-to-string` -------------------------

  (declare %sink-release-uninterruptible (HtmlSink -> (eff:Effect :r :e Unit)))
  (define (%sink-release-uninterruptible sink)
    (do
      (already? <- (eff:ref-modify (.sink-released sink) (fn (r) (Tuple r True))))
      (if already?
          (eff:eff-unit)
          (let ((rt (eff:runtime-handle-raw (.sink-rt sink)))
                (sid (.sink-id sink)))
            (eff:eff-sync (fn () (progn (lisp (-> eff:RawVal) (rt sid) (ffi:html-sink-release rt sid)) Unit)))))))

  (declare with-html-sink (eff:HasHtml :r => (HtmlSink -> (eff:Effect :r HtmlError :a)) -> (eff:Effect :r HtmlError :a)))
  (define (with-html-sink use-fn)
    "Acquire a scoped regional `HtmlSink` deriving its exact per-slot cap from verified `R`
     with guaranteed 0-leak release."
    (eff:eff-bracket
     (do
       (rt-h <- (eff:eff-asks eff:html-handle))
       (let rt = (eff:runtime-handle-raw rt-h))
       (sid <- (eff:from-ffi-rt html-error-from-status rt "html-sink-create"
                 (fn () (lisp (-> (Result I32 U64)) (rt)
                          (rt:ffi-result (ffi:html-sink-create rt))))))
       (rel <- (eff:ref-make False))
       (eff:eff-succeed (HtmlSink rt-h sid rel)))
     (fn (sink _) (%sink-release-uninterruptible sink))
     use-fn))

  (declare %sink-finish-to-string (HtmlSink -> (eff:Effect :r HtmlError String)))
  (define (%sink-finish-to-string sink)
    (let ((rt (eff:runtime-handle-raw (.sink-rt sink)))
          (sid (.sink-id sink)))
      (eff:eff-uninterruptible
       (do
         (html <- (eff:from-ffi-rt html-error-from-status rt "html-sink-finish"
                    (fn () (lisp (-> (Result I32 String)) (rt sid)
                             (rt:ffi-result (ffi:html-sink-finish rt sid))))))
         (eff:ref-set (.sink-released sink) True)
         (eff:eff-succeed html)))))

  (declare render-html-to-string (eff:HasHtml :r => (HtmlSink -> (eff:Effect :r HtmlError Unit)) -> (eff:Effect :r HtmlError String)))
  (define (render-html-to-string render-fn)
    "Render `render-fn` through a scoped regional `HtmlSink` deriving its exact per-slot cap from verified `R`."
    (with-html-sink
      (fn (sink)
        (do
          (render-fn sink)
          (%sink-finish-to-string sink)))))

  ;; Out-of-order HTML5 Declarative Shadow DOM (`DSD`) Suspense ----------------

  (declare html-suspense-begin (eff:HasHtml :r => U32 -> (eff:Effect :r HtmlError SuspenseHandle)))
  (define (html-suspense-begin boundary-count)
    (do
      (rt-h <- (eff:eff-asks eff:html-handle))
      (let rt = (eff:runtime-handle-raw rt-h))
      (stream-id <- (eff:from-ffi-rt html-error-from-status rt "html-suspense-begin"
                      (fn () (lisp (-> (Result I32 U64)) (rt boundary-count)
                               (rt:ffi-result (ffi:html-suspense-begin rt boundary-count))))))
      (eff:eff-succeed (SuspenseHandle rt-h stream-id boundary-count))))

  (declare html-suspense-submit-slot (SuspenseHandle * U32 * String * U64 * String -> (eff:Effect :r HtmlError U32)))
  (define (html-suspense-submit-slot handle slot-index slot-name delay-ms body-text)
    (let ((rt (eff:runtime-handle-raw (.suspense-rt handle)))
          (sid (.suspense-stream-id handle)))
      (do
        (eff:require-non-empty slot-name (HtmlInvalidArg "html-suspense-submit-slot: slot-name must not be empty"))
        (ev <- (eff:await-runtime-op
                (fn (_ op-id)
                  (lisp (-> I32) (rt sid op-id slot-index slot-name delay-ms body-text)
                    (ffi:html-suspense-submit-slot
                     rt sid op-id slot-index slot-name delay-ms body-text)))))
        (let st = (eff:async-event-status ev))
        (eff:require (== st 0)
                     (html-error-from-status st (eff:runtime-last-error-detail rt st "html-suspense-submit-slot")))
        (eff:eff-succeed slot-index)))))

(eff:def-ffi-effect html-suspense-finish ((handle SuspenseHandle) -> :string)
  :from-handle (handle .suspense-rt)
  :err HtmlError :err-fn html-error-from-status
  :ctx "html-suspense-finish"
  :let-binds ((sid (.suspense-stream-id handle)))
  :lisp (ffi:html-suspense-finish rt-raw sid))

(coalton-toplevel

  (declare %build-suspense-slot-effects
           (SuspenseHandle * U32 * (List SuspenseSlot) -> (List (eff:Effect :r HtmlError U32))))
  (define (%build-suspense-slot-effects handle idx slots)
    (match slots
      ((Nil) Nil)
      ((Cons slot rest)
       (Cons (html-suspense-submit-slot handle idx (.slot-name slot) (.slot-delay-ms slot) (.slot-body slot))
             (%build-suspense-slot-effects handle (+ idx 1) rest)))))

  (declare render-suspense-slots (eff:HasHtml :r => (List SuspenseSlot) -> (eff:Effect :r HtmlError String)))
  (define (render-suspense-slots slots)
    "Execute out-of-order Tokio/EventRing DSD Suspense slots concurrently and render the settled document."
    (let ((cnt (lisp (-> U32) (slots) (cl:length slots))))
      (do
        (handle <- (html-suspense-begin cnt))
        (match slots
          ((Nil) (eff:eff-unit))
          (_     (eff:eff-void (eff:all-concurrent (%build-suspense-slot-effects handle 0 slots)))))
        (html-suspense-finish handle)))))

;; HTTP-Streamed Out-of-Order HTML5 DSD Suspense -------------------------------

(eff:def-ffi-effect html-http-suspense-begin
    ((request-id :u64) (prefix-sink HtmlSink) (suffix-sink HtmlSink) (boundary-count :u32) -> :unit)
  :cap eff:HasHtml :handle eff:html-handle
  :err HtmlError :err-fn html-error-from-status
  :ctx "html-http-suspense-begin" :status cl:t
  :let-binds ((prefix-id (.sink-id prefix-sink))
              (suffix-id (.sink-id suffix-sink)))
  :lisp (ffi:html-http-suspense-begin rt-raw request-id prefix-id suffix-id boundary-count))

(eff:def-ffi-effect html-http-suspense-resolve-slot
    ((request-id :u64) (slot-name :string) (chunk-sink HtmlSink) -> :bool)
  :cap eff:HasHtml :handle eff:html-handle
  :err HtmlError :err-fn html-error-from-status
  :ctx "html-http-suspense-resolve-slot"
  :validate ((eff:require-non-empty slot-name
               (HtmlInvalidArg "html-http-suspense-resolve-slot: slot-name must not be empty")))
  :let-binds ((chunk-id (.sink-id chunk-sink)))
  :lisp (ffi:html-http-suspense-resolve-slot rt-raw request-id slot-name chunk-id))

(eff:def-ffi-effect html-http-suspense-abort ((request-id :u64) -> :unit)
  :cap eff:HasHtml :handle eff:html-handle
  :err HtmlError :err-fn html-error-from-status
  :ctx "html-http-suspense-abort" :status cl:t
  :lisp (ffi:html-http-suspense-abort rt-raw request-id))

(coalton-toplevel

  (declare with-http-suspense
           ((eff:HasHtml :r) => U64 * HtmlSink * HtmlSink * U32 * (U64 -> (eff:Effect :r HtmlError :a))
            -> (eff:Effect :r HtmlError :a)))
  (define (with-http-suspense request-id prefix-sink suffix-sink boundary-count use-fn)
    "Begin an HTTP-streamed out-of-order HTML5 DSD Suspense response on `request-id`,
     execute `use-fn`, and guarantee `html-http-suspense-abort` on error, defect,
     interruption, or incomplete exit (idempotent no-op when all slots already settled)."
    (eff:eff-bracket
     (do
       (html-http-suspense-begin request-id prefix-sink suffix-sink boundary-count)
       (eff:eff-succeed request-id))
     (fn (req-id _)
       (eff:eff-ignore (html-http-suspense-abort req-id)))
     use-fn))

  (declare %emit-inline-suspense-slots
           (HtmlSink * (List (Tuple String (HtmlSink -> (eff:Effect :r HtmlError Unit))))
            -> (eff:Effect :r HtmlError Unit)))
  (define (%emit-inline-suspense-slots sink slots)
    (match slots
      ((Nil) (eff:eff-unit))
      ((Cons (Tuple slot-name render-fn) rest)
       (do
         (eff:require-non-empty slot-name
                                (HtmlInvalidArg "render-suspense-document: slot-name must not be empty"))
         (html-sink-open-tag sink "div" False)
         (html-sink-attr sink "slot" slot-name)
         (render-fn sink)
         (html-sink-close-tag sink "div")
         (%emit-inline-suspense-slots sink rest)))))

  (declare render-suspense-document
           (eff:HasHtml :r => (SuspenseDocument :r) -> (eff:Effect :r HtmlError String)))
  (define (render-suspense-document doc)
    "Render a balanced `SuspenseDocument` into a single UTF-8 HTML5 DSD string
     (prefix + `<div slot=\"...\">` chunks + suffix) using a regional `HtmlSink` sized from `R`."
    (render-html-to-string
      (fn (sink)
        (do
          ((.suspense-prefix doc) sink)
          (%emit-inline-suspense-slots sink (.suspense-slots doc))
          ((.suspense-suffix doc) sink)))))

  (declare %resolve-http-suspense-slots
           (eff:HasHtml :r => U64 * (List (Tuple String (HtmlSink -> (eff:Effect :r HtmlError Unit))))
            -> (eff:Effect :r HtmlError Unit)))
  (define (%resolve-http-suspense-slots request-id slots)
    (match slots
      ((Nil) (eff:eff-unit))
      ((Cons (Tuple slot-name render-fn) rest)
       (do
         (with-html-sink
           (fn (slot-sink)
             (do
               (render-fn slot-sink)
               (html-sink-text slot-sink "")
               (eff:eff-void (html-http-suspense-resolve-slot request-id slot-name slot-sink)))))
         (%resolve-http-suspense-slots request-id rest)))))

  (declare stream-http-suspense
           (eff:HasHtml :r => U64 * (SuspenseDocument :r) -> (eff:Effect :r HtmlError Unit)))
  (define (stream-http-suspense request-id doc)
    "Stream a balanced `SuspenseDocument` as chunked out-of-order HTTP HTML5 DSD Suspense on `request-id`
     with guaranteed abort cleanup on error, defect, or interruption."
    (let ((slots (.suspense-slots doc)))
      (let ((slot-cnt (lisp (-> U32) (slots) (cl:length slots))))
        (with-html-sink
          (fn (prefix-sink)
            (do
              ((.suspense-prefix doc) prefix-sink)
              (html-sink-text prefix-sink "")
              (with-html-sink
                (fn (suffix-sink)
                  (do
                    ((.suspense-suffix doc) suffix-sink)
                    (html-sink-text suffix-sink "")
                    (with-http-suspense request-id prefix-sink suffix-sink slot-cnt
                      (fn (rid) (%resolve-http-suspense-slots rid slots))))))))))))

  ;; Datastar v1 SSE formatting ------------------------------------------------

  (declare datastar-patch-elements (HtmlSink * String * DatastarMode -> (eff:Effect :r HtmlError String)))
  (define (datastar-patch-elements sink selector mode)
    "Format a Datastar v1 `datastar-patch-elements` SSE frame from `sink` using two-phase sizing in `R`."
    (let ((rt (eff:runtime-handle-raw (.sink-rt sink)))
          (sid (.sink-id sink))
          (mode-code (datastar-mode-code mode)))
      (eff:eff-uninterruptible
       (do
         (sse <- (eff:from-ffi-rt html-error-from-status rt "datastar-patch-elements"
                   (fn () (lisp (-> (Result I32 String)) (rt selector mode-code sid)
                            (rt:ffi-result (ffi:html-datastar-patch-elements
                                            rt selector mode-code sid))))))
         (eff:ref-set (.sink-released sink) True)
         (eff:eff-succeed sse)))))

  (declare datastar-patch-signals ((eff:HasHtml :r) (eff:JsonEncode :a) => :a -> (eff:Effect :r HtmlError String)))
  (define (datastar-patch-signals signals)
    "Serialize `signals` via Rust regional `JsonWriter` and format a Datastar v1
     `datastar-patch-signals` SSE frame with exact sizing derived from verified `R`."
    (do
      (rt-h <- (eff:eff-asks eff:html-handle))
      (let rt = (eff:runtime-handle-raw rt-h))
      (encoded-json <- (%encode-json-on rt-h signals))
      (eff:from-ffi-rt html-error-from-status rt "datastar-patch-signals"
        (fn () (lisp (-> (Result I32 String)) (rt encoded-json)
                 (rt:ffi-result (ffi:html-datastar-patch-signals rt encoded-json))))))))
