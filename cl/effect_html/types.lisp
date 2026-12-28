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
  (ffi:+mandrill-status-missing-capability+ HtmlMissingCapability)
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
                               (ffi:html-sink-close-tag rt-raw sid tag))))

(coalton-toplevel

  (declare %require-sink-checkpoint-step (HtmlSink -> (eff:Effect :r HtmlError Unit)))
  (define (%require-sink-checkpoint-step sink)
    (do
      (released? <- (eff:ref-get (.sink-released sink)))
      (let sid = (.sink-id sink))
      (eff:require
       (lisp (-> Boolean) (sid released?)
         (cl:and (cl:integerp sid)
                 (cl:> sid 0)
                 (cl:eq (cl:first (fk:html-sink-checkpoint-step
                                   sid
                                   (cl:if released?
                                          cl:nil
                                          (cl:list (cl:cons sid (cl:list 0 cl:nil 0))))))
                        :ok)))
       (HtmlNotFound "html-sink-checkpoint: sink already released or invalid handle"))))

  (declare %require-sink-rollback-step (HtmlSink * U64 -> (eff:Effect :r HtmlError Unit)))
  (define (%require-sink-rollback-step sink checkpoint)
    (do
      (released? <- (eff:ref-get (.sink-released sink)))
      (let sid = (.sink-id sink))
      (eff:require
       (lisp (-> Boolean) (sid checkpoint released?)
         (cl:and (cl:integerp sid)
                 (cl:> sid 0)
                 (cl:integerp checkpoint)
                 (cl:>= checkpoint 0)
                 (cl:eq (cl:first (fk:html-sink-rollback-step
                                   sid checkpoint
                                   (cl:if released?
                                          cl:nil
                                          (cl:list (cl:cons sid (cl:list checkpoint cl:nil checkpoint))))))
                        :ok)))
       (HtmlNotFound "html-sink-rollback: sink already released or invalid handle")))))

(eff:def-ffi-effect html-sink-rollback ((sink HtmlSink) (checkpoint :u64) -> :unit)
  :from-handle (sink .sink-rt)
  :err HtmlError :err-fn html-error-from-status
  :ctx "html-sink-rollback" :status cl:t
  :validate ((%require-sink-rollback-step sink checkpoint))
  :let-binds ((sid (.sink-id sink)))
  :lisp (ffi:html-sink-rollback rt-raw sid checkpoint))

(eff:def-ffi-effect html-sink-checkpoint ((sink HtmlSink) -> :u64)
  :from-handle (sink .sink-rt)
  :err HtmlError :err-fn html-error-from-status
  :ctx "html-sink-checkpoint"
  :validate ((%require-sink-checkpoint-step sink))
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
    (let ((rt (eff:runtime-handle-raw (.sink-rt sink)))
          (sid (.sink-id sink)))
      (do
        (already? <- (eff:ref-modify (.sink-released sink) (fn (r) (Tuple r True))))
        (if (lisp (-> Boolean) (sid already?)
              (cl:and (cl:integerp sid)
                      (cl:> sid 0)
                      (cl:eq (cl:first (fk:html-sink-release-step
                                        sid
                                        (cl:if already?
                                               cl:nil
                                               (cl:list (cl:cons sid (cl:list 0 cl:nil 0))))))
                             :ok)))
            (eff:eff-sync (fn () (progn (lisp (-> eff:RawVal) (rt sid) (ffi:html-sink-release rt sid)) Unit)))
            (eff:eff-unit)))))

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
         (released? <- (eff:ref-get (.sink-released sink)))
         (eff:require
          (lisp (-> Boolean) (sid released?)
            (cl:and (cl:integerp sid)
                    (cl:> sid 0)
                    (cl:eq (cl:first (fk:html-sink-finish-step
                                      sid 0
                                      (cl:if released?
                                             cl:nil
                                             (cl:list (cl:cons sid (cl:list 0 cl:nil 0))))))
                           :ok)))
          (HtmlNotFound "html-sink-finish: sink already released or invalid handle"))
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

  (declare %build-http-suspense-slot-effects
           (eff:HasHtml :r => U64 * (List (Tuple String (HtmlSink -> (eff:Effect :r HtmlError Unit))))
            -> (List (eff:Effect :r HtmlError Unit))))
  (define (%build-http-suspense-slot-effects request-id slots)
    (match slots
      ((Nil) Nil)
      ((Cons (Tuple slot-name render-fn) rest)
       (Cons
        (with-html-sink
          (fn (slot-sink)
            (do
              (render-fn slot-sink)
              (html-sink-text slot-sink "")
              (eff:eff-void (html-http-suspense-resolve-slot request-id slot-name slot-sink)))))
        (%build-http-suspense-slot-effects request-id rest)))))

  (declare %resolve-http-suspense-slots
           (eff:HasHtml :r => U64 * (List (Tuple String (HtmlSink -> (eff:Effect :r HtmlError Unit))))
            -> (eff:Effect :r HtmlError Unit)))
  (define (%resolve-http-suspense-slots request-id slots)
    (match slots
      ((Nil) (eff:eff-unit))
      (_     (eff:eff-void (eff:all-concurrent (%build-http-suspense-slot-effects request-id slots))))))

  (declare stream-http-suspense
           (eff:HasHtml :r => U64 * (SuspenseDocument :r) -> (eff:Effect :r HtmlError Unit)))
  (define (stream-http-suspense request-id doc)
    "Stream a balanced `SuspenseDocument` as chunked out-of-order HTTP HTML5 DSD Suspense on `request-id`
     resolving all slots concurrently via `eff:all-concurrent`, with guaranteed abort cleanup on error,
     defect, or interruption."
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

;; Phase R15 Full `crates/effect_html` Types & ACL2 Domain 22 Wired Ops --------

(coalton-toplevel

  (define-type ShadowRootMode
    ShadowRootOpen
    ShadowRootClosed)

  (declare shadow-root-mode->u32 (ShadowRootMode -> U32))
  (define (shadow-root-mode->u32 m)
    (match m
      ((ShadowRootOpen)   (lisp (-> U32) () ffi:+mandrill-shadow-root-open+))
      ((ShadowRootClosed) (lisp (-> U32) () ffi:+mandrill-shadow-root-closed+))))

  (define-type SlotFaultKind
    SlotFaultOk
    SlotFaultExpectedError
    SlotFaultTimeout
    SlotFaultDie
    SlotFaultMemoryError
    SlotFaultInterrupted)

  (declare slot-fault-kind->u32 (SlotFaultKind -> U32))
  (define (slot-fault-kind->u32 k)
    (match k
      ((SlotFaultOk)            (lisp (-> U32) () ffi:+mandrill-html-slot-fault-ok+))
      ((SlotFaultExpectedError) (lisp (-> U32) () ffi:+mandrill-html-slot-fault-expected-error+))
      ((SlotFaultTimeout)       (lisp (-> U32) () ffi:+mandrill-html-slot-fault-timeout+))
      ((SlotFaultDie)           (lisp (-> U32) () ffi:+mandrill-html-slot-fault-die+))
      ((SlotFaultMemoryError)   (lisp (-> U32) () ffi:+mandrill-html-slot-fault-memory-error+))
      ((SlotFaultInterrupted)   (lisp (-> U32) () ffi:+mandrill-html-slot-fault-interrupted+))))

  (declare slot-fault-isolates? (SlotFaultKind -> Boolean))
  (define (slot-fault-isolates? k)
    "True iff `k` isolates to its slot fallback per ACL2 `fk:hsusp-fault-isolates-p`."
    (let ((code (slot-fault-kind->u32 k)))
      (lisp (-> Boolean) (code)
        (cl:not (cl:null (fk:hsusp-fault-isolates-p code))))))

  (declare %str-byte-codes-comment-safe? (String -> Boolean))
  (define (%str-byte-codes-comment-safe? s)
    (lisp (-> Boolean) (s)
      (cl:not (cl:null (fk:html-sec-comment-safe-p
                        (cl:loop :for ch :across s :collect (cl:char-code ch)))))))

  (declare %str-byte-codes-raw-text-safe? (String -> Boolean))
  (define (%str-byte-codes-raw-text-safe? s)
    (lisp (-> Boolean) (s)
      (cl:not (cl:null (fk:html-sec-raw-text-safe-p
                        (cl:loop :for ch :across s :collect (cl:char-code ch)))))))

  (declare %str-byte-codes-sse-line-safe? (String -> Boolean))
  (define (%str-byte-codes-sse-line-safe? s)
    (lisp (-> Boolean) (s)
      (cl:not (cl:null (fk:html-sec-sse-line-safe-p
                        (cl:loop :for ch :across s :collect (cl:char-code ch)))))))

  (declare %ds-mode-valid? (U32 -> Boolean))
  (define (%ds-mode-valid? code)
    (lisp (-> Boolean) (code)
      (cl:not (cl:null (fk:ds-patch-mode-valid-p code)))))

  (declare %shadow-mode-valid? (U32 -> Boolean))
  (define (%shadow-mode-valid? code)
    (lisp (-> Boolean) (code)
      (cl:not (cl:null (fk:html-sec-shadow-mode-valid-p code)))))

  (declare html-runtime-chunk-slot-demand (U32 * U32 * U32 -> U64))
  (define (html-runtime-chunk-slot-demand max-streams max-suspense max-boundaries)
    "Compute exact `HtmlRuntimeDemand` chunk-slot count via ACL2 `fk:hsusp-chunk-slot-demand`."
    (lisp (-> U64) (max-streams max-suspense max-boundaries)
      (fk:hsusp-chunk-slot-demand max-streams max-suspense max-boundaries))))

(eff:def-record HtmlRuntimeConfig (:prefix html-runtime-config :builder html-runtime-config)
  (:max-concurrent-streams      :u32 :default 4)
  (:max-concurrent-suspense     :u32 :default 2)
  (:max-boundaries-per-suspense :u32 :default 4)
  (:max-prefix-bytes            :u32 :default (effect:bytes 16 kb))
  (:max-suffix-bytes            :u32 :default (effect:bytes 4 kb))
  (:max-chunk-bytes             :u32 :default (effect:bytes 64 kb))
  (:max-sse-frame-bytes         :u32 :default (effect:bytes 16 kb))
  (:panic-message-bytes         :u32 :default (effect:bytes 256 b)))

(eff:def-record HtmlRuntimeStats (:prefix html-runtime-stats)
  (:configured                    :u32)
  (:required-alignment            :u32)
  (:total-partition-bytes         :u64)
  (:suspense-run-frames           :u64)
  (:chunk-pool-capacity           :u64)
  (:chunk-pool-active             :u64)
  (:chunk-pool-high-water         :u64)
  (:suspense-lanes-capacity       :u64)
  (:suspense-lanes-active         :u64)
  (:active-progressive-streams    :u64)
  (:active-suspense-sessions      :u64)
  (:active-http-suspense-sessions :u64))

(eff:def-record HtmlSuspenseConfig (:prefix html-suspense-config :builder html-suspense-config)
  (:shadow-mode     ShadowRootMode :default effect-html:ShadowRootOpen)
  (:delegates-focus :bool          :accessor html-suspense-config-delegates-focus? :default coalton:False)
  (:clonable        :bool          :accessor html-suspense-config-clonable?        :default coalton:False)
  (:serializable    :bool          :accessor html-suspense-config-serializable?    :default coalton:False)
  (:timeout-ms      :u64           :default 0)
  (:max-boundaries  :u32           :default 0))

(eff:def-record HtmlSuspenseSlotV2 (:prefix html-suspense-slot-v2 :builder html-suspense-slot-v2)
  (:fault-kind     SlotFaultKind :default effect-html:SlotFaultOk)
  (:delay-ms       :u64          :default 0)
  (:timeout-ms     :u64          :default 0)
  (:name           :string)
  (:ok-markup      :string       :default "")
  (:err-markup     :string       :default "")
  (:timeout-markup :string       :default ""))

(eff:def-record DatastarPatchOptions (:prefix datastar-patch-options :builder datastar-patch-options)
  (:mode                DatastarMode :default effect-html:DatastarOuter)
  (:use-view-transition :bool        :accessor datastar-patch-options-use-view-transition? :default coalton:False)
  (:only-if-missing     :bool        :accessor datastar-patch-options-only-if-missing?     :default coalton:False)
  (:selector            :string      :default "")
  (:event-id            :string      :default "")
  (:if-missing-policy   :string      :default ""))

(eff:def-record ProgressiveHandle ()
  (:progressive-rt        eff:RuntimeHandle :accessor %progressive-rt)
  (:progressive-stream-id :u64              :accessor progressive-stream-id))

(coalton-toplevel

  (declare default-html-suspense-config (U32 -> HtmlSuspenseConfig))
  (define (default-html-suspense-config max-boundaries)
    (html-suspense-config :max-boundaries max-boundaries))

  ;; 1. Regional `HtmlRuntime` configure & stats
  (declare html-runtime-configure ((eff:HasHtml :r) => HtmlRuntimeConfig -> (eff:Effect :r HtmlError Unit)))
  (define (html-runtime-configure cfg)
    (let ((mcs (html-runtime-config-max-concurrent-streams cfg))
          (msu (html-runtime-config-max-concurrent-suspense cfg))
          (mb  (html-runtime-config-max-boundaries-per-suspense cfg))
          (mpr (html-runtime-config-max-prefix-bytes cfg))
          (msx (html-runtime-config-max-suffix-bytes cfg))
          (mch (html-runtime-config-max-chunk-bytes cfg))
          (mse (html-runtime-config-max-sse-frame-bytes cfg))
          (mpm (html-runtime-config-panic-message-bytes cfg)))
      (do
        (match (lisp (-> (Result String Unit)) (mcs msu mb mpr msx mch mse mpm)
                 (cl:let ((res (fk:validate-html-runtime-config mcs msu mb mpr msx mch mse mpm)))
                   (cl:if (cl:eq (cl:first res) :ok)
                          (rt:make-result-ok rt:*coalton-unit*)
                          (rt:make-result-err (cl:format cl:nil "html-runtime-configure rejected by ACL2 Domain 22 validator (~S)" (cl:second res))))))
          ((Err msg) (eff:eff-fail (HtmlInvalidArg msg)))
          ((Ok _) (eff:eff-unit)))
        (rt-raw <- (eff:asks-rt eff:html-handle))
        (eff:from-ffi-rt html-error-from-status rt-raw "html-runtime-configure"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw mcs msu mb mpr msx mch mse mpm)
                   (rt:ffi-status
                    (ffi:html-runtime-configure
                     rt-raw
                     (ffi:make-html-runtime-config
                      :max-concurrent-streams mcs
                      :max-concurrent-suspense msu
                      :max-boundaries-per-suspense mb
                      :max-prefix-bytes mpr
                      :max-suffix-bytes msx
                      :max-chunk-bytes mch
                      :max-sse-frame-bytes mse
                      :panic-message-bytes mpm)))))))))

  (declare html-runtime-stats ((eff:HasHtml :r) => Void -> (eff:Effect :r HtmlError HtmlRuntimeStats)))
  (define (html-runtime-stats)
    (let ((mk (the (U32 * U32 * U64 * U64 * U64 * U64 * U64 * U64 * U64 * U64 * U64 * U64 -> HtmlRuntimeStats)
                   HtmlRuntimeStats)))
      (do
        (rt-raw <- (eff:asks-rt eff:html-handle))
        (eff:from-ffi-rt html-error-from-status rt-raw "html-runtime-stats"
        (fn () (lisp (-> (Result I32 HtmlRuntimeStats)) (rt-raw mk)
                 (cl:multiple-value-bind (st s) (ffi:html-runtime-stats rt-raw)
                   (cl:if (cl:zerop st)
                          (rt:make-result-ok
                           (coalton:call-coalton-function
                            mk
                            (ffi:html-runtime-stats-configured s)
                            (ffi:html-runtime-stats-required-alignment s)
                            (ffi:html-runtime-stats-total-partition-bytes s)
                            (ffi:html-runtime-stats-suspense-run-frames s)
                            (ffi:html-runtime-stats-chunk-pool-capacity s)
                            (ffi:html-runtime-stats-chunk-pool-active s)
                            (ffi:html-runtime-stats-chunk-pool-high-water s)
                            (ffi:html-runtime-stats-suspense-lanes-capacity s)
                            (ffi:html-runtime-stats-suspense-lanes-active s)
                            (ffi:html-runtime-stats-active-progressive-streams s)
                            (ffi:html-runtime-stats-active-suspense-sessions s)
                            (ffi:html-runtime-stats-active-http-suspense-sessions s)))
                          (rt:make-result-err st)))))))))

  ;; 2. Checked comments, raw-text, LD-JSON, ShadowRoot, outlet, localized, CSP meta
  (declare html-write-comment (HtmlSink * String -> (eff:Effect :r HtmlError Unit)))
  (define (html-write-comment sink body)
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink)))
      (do
        (eff:require (%str-byte-codes-comment-safe? body)
                     (HtmlProtocolError "html-write-comment: comment breakout '--' rejected by ACL2 html-sec-comment-safe-p"))
        (eff:from-ffi-rt html-error-from-status rt-raw "html-write-comment"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid body)
                   (rt:ffi-status (ffi:html-sink-write-comment rt-raw sid body))))))))

  (declare html-write-raw-text (HtmlSink * String * String -> (eff:Effect :r HtmlError Unit)))
  (define (html-write-raw-text sink tag body)
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink)))
      (do
        (eff:require (%str-byte-codes-raw-text-safe? body)
                     (HtmlProtocolError "html-write-raw-text: raw-text breakout '</' rejected by ACL2 html-sec-raw-text-safe-p"))
        (eff:from-ffi-rt html-error-from-status rt-raw "html-write-raw-text"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid tag body)
                   (rt:ffi-status (ffi:html-sink-write-raw-text rt-raw sid tag body))))))))

  (declare html-write-ld-json (HtmlSink * String -> (eff:Effect :r HtmlError Unit)))
  (define (html-write-ld-json sink json-str)
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-write-ld-json"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid json-str)
                 (rt:ffi-status (ffi:html-sink-write-ld-json rt-raw sid json-str)))))))

  (declare html-write-shadow-root (HtmlSink * HtmlSuspenseConfig * HtmlSink -> (eff:Effect :r HtmlError Unit)))
  (define (html-write-shadow-root sink cfg inner-sink)
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (isid   (.sink-id inner-sink))
          (sm     (shadow-root-mode->u32 (html-suspense-config-shadow-mode cfg)))
          (df     (html-suspense-config-delegates-focus? cfg))
          (cl     (html-suspense-config-clonable? cfg))
          (sr     (html-suspense-config-serializable? cfg))
          (tmo    (html-suspense-config-timeout-ms cfg))
          (mb     (html-suspense-config-max-boundaries cfg)))
      (do
        (eff:require (%shadow-mode-valid? sm)
                     (HtmlInvalidArg "html-write-shadow-root: invalid shadow root mode"))
        (eff:from-ffi-rt html-error-from-status rt-raw "html-write-shadow-root"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid isid sm df cl sr tmo mb)
                   (rt:ffi-status
                    (ffi:html-sink-write-shadow-root
                     rt-raw sid
                     (ffi:make-html-suspense-config
                      :shadow-mode sm :delegates-focus df :clonable cl
                      :serializable sr :timeout-ms tmo :max-boundaries mb)
                     isid))))))))

  (declare html-stream-outlet (HtmlSink -> (eff:Effect :r HtmlError Unit)))
  (define (html-stream-outlet sink)
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-stream-outlet"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid)
                 (rt:ffi-status (ffi:html-sink-stream-outlet rt-raw sid)))))))

  (declare html-write-localized (HtmlSink * U64 * String * String * (List (Tuple String String)) -> (eff:Effect :r HtmlError Unit)))
  (define (html-write-localized sink gen-id locale key args)
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (alist  (eff:pairs->cl-alist args)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-write-localized"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid gen-id locale key alist)
                 (rt:ffi-status (ffi:html-sink-write-localized rt-raw sid gen-id locale key alist)))))))

  (declare html-write-ui-sdk-csp-meta (HtmlSink * String -> (eff:Effect :r HtmlError Unit)))
  (define (html-write-ui-sdk-csp-meta sink nonce)
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-write-ui-sdk-csp-meta"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid nonce)
                 (rt:ffi-status (ffi:html-sink-write-ui-sdk-csp-meta rt-raw sid nonce)))))))

  ;; 3. Pure predicate & `@ui-sdk/web` metadata queries
  (declare html-check-safe-url (String -> (Result HtmlError Boolean)))
  (define (html-check-safe-url url)
    (let ((mk-err (the (I32 * String -> HtmlError) html-error-from-status)))
      (lisp (-> (Result HtmlError Boolean)) (url mk-err)
        (cl:multiple-value-bind (st safe-p) (ffi:html-check-safe-url url)
          (cl:if (cl:zerop st)
                 (rt:make-result-ok (cl:if safe-p coalton:True coalton:False))
                 (rt:make-result-err (coalton:call-coalton-function mk-err st "html-check-safe-url")))))))

  (declare html-is-url-attr (String -> (Result HtmlError Boolean)))
  (define (html-is-url-attr name)
    (let ((mk-err (the (I32 * String -> HtmlError) html-error-from-status)))
      (lisp (-> (Result HtmlError Boolean)) (name mk-err)
        (cl:multiple-value-bind (st is-url-p) (ffi:html-is-url-attr name)
          (cl:if (cl:zerop st)
                 (rt:make-result-ok (cl:if is-url-p coalton:True coalton:False))
                 (rt:make-result-err (coalton:call-coalton-function mk-err st "html-is-url-attr")))))))

  (declare html-ui-sdk-component-count (Void -> (Result HtmlError U32)))
  (define (html-ui-sdk-component-count)
    (let ((mk-err (the (I32 * String -> HtmlError) html-error-from-status)))
      (lisp (-> (Result HtmlError U32)) (mk-err)
        (cl:multiple-value-bind (st cnt) (ffi:html-ui-sdk-component-count)
          (cl:if (cl:zerop st)
                 (rt:make-result-ok cnt)
                 (rt:make-result-err (coalton:call-coalton-function mk-err st "html-ui-sdk-component-count")))))))

  (declare html-ui-sdk-component-name (U32 -> (Result HtmlError String)))
  (define (html-ui-sdk-component-name index)
    (let ((mk-err (the (I32 * String -> HtmlError) html-error-from-status)))
      (lisp (-> (Result HtmlError String)) (index mk-err)
        (cl:multiple-value-bind (st name) (ffi:html-ui-sdk-component-name index)
          (cl:if (cl:zerop st)
                 (rt:make-result-ok (cl:or name ""))
                 (rt:make-result-err (coalton:call-coalton-function mk-err st "html-ui-sdk-component-name")))))))

  ;; 4. Suspense V2 & HTTP Suspense V2
  (declare html-suspense-begin-v2 (eff:HasHtml :r => HtmlSuspenseConfig -> (eff:Effect :r HtmlError SuspenseHandle)))
  (define (html-suspense-begin-v2 cfg)
    (let ((sm  (shadow-root-mode->u32 (html-suspense-config-shadow-mode cfg)))
          (df  (html-suspense-config-delegates-focus? cfg))
          (cl  (html-suspense-config-clonable? cfg))
          (sr  (html-suspense-config-serializable? cfg))
          (tmo (html-suspense-config-timeout-ms cfg))
          (mb  (html-suspense-config-max-boundaries cfg)))
      (do
        (eff:require (%shadow-mode-valid? sm)
                     (HtmlInvalidArg "html-suspense-begin-v2: invalid shadow root mode"))
        (rt-h <- (eff:eff-asks eff:html-handle))
        (let rt-raw = (eff:runtime-handle-raw rt-h))
        (stream-id <- (eff:from-ffi-rt html-error-from-status rt-raw "html-suspense-begin-v2"
                        (fn () (lisp (-> (Result I32 U64)) (rt-raw sm df cl sr tmo mb)
                                 (rt:ffi-result
                                  (ffi:html-suspense-begin-v2
                                   rt-raw
                                   (ffi:make-html-suspense-config
                                    :shadow-mode sm :delegates-focus df :clonable cl
                                    :serializable sr :timeout-ms tmo :max-boundaries mb)))))))
        (eff:eff-succeed (SuspenseHandle rt-h stream-id mb)))))

  (declare html-suspense-submit-slot-v2 (SuspenseHandle * U32 * HtmlSuspenseSlotV2 -> (eff:Effect :r HtmlError U32)))
  (define (html-suspense-submit-slot-v2 handle slot-index slot)
    (let ((rt-raw (eff:runtime-handle-raw (.suspense-rt handle)))
          (sid    (.suspense-stream-id handle))
          (fk     (slot-fault-kind->u32 (html-suspense-slot-v2-fault-kind slot)))
          (delay  (html-suspense-slot-v2-delay-ms slot))
          (tmo    (html-suspense-slot-v2-timeout-ms slot))
          (sname  (html-suspense-slot-v2-name slot))
          (ok-m   (html-suspense-slot-v2-ok-markup slot))
          (err-m  (html-suspense-slot-v2-err-markup slot))
          (tmo-m  (html-suspense-slot-v2-timeout-markup slot)))
      (do
        (eff:require-non-empty sname (HtmlInvalidArg "html-suspense-submit-slot-v2: slot name must not be empty"))
        (ev <- (eff:await-runtime-op
                (fn (_ op-id)
                  (lisp (-> I32) (rt-raw sid op-id slot-index fk delay tmo sname ok-m err-m tmo-m)
                    (ffi:html-suspense-submit-slot-v2
                     rt-raw sid op-id
                     (ffi:make-html-suspense-slot-v2
                      :slot-index slot-index :fault-kind fk :delay-ms delay :timeout-ms tmo
                      :slot-name sname :ok-markup ok-m :err-markup err-m :timeout-markup tmo-m))))))
        (let st = (eff:async-event-status ev))
        (eff:require (== st 0)
                     (html-error-from-status st (eff:runtime-last-error-detail rt-raw st "html-suspense-submit-slot-v2")))
        (eff:eff-succeed slot-index))))

  (declare html-suspense-abort (SuspenseHandle -> (eff:Effect :r HtmlError Unit)))
  (define (html-suspense-abort handle)
    (let ((rt-raw (eff:runtime-handle-raw (.suspense-rt handle)))
          (sid    (.suspense-stream-id handle)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-suspense-abort"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid)
                 (rt:ffi-status (ffi:html-suspense-abort rt-raw sid)))))))

  (declare %build-suspense-v2-slot-effects
           (SuspenseHandle * U32 * (List HtmlSuspenseSlotV2) -> (List (eff:Effect :r HtmlError U32))))
  (define (%build-suspense-v2-slot-effects handle idx slots)
    (match slots
      ((Nil) Nil)
      ((Cons slot rest)
       (Cons (html-suspense-submit-slot-v2 handle idx slot)
             (%build-suspense-v2-slot-effects handle (+ idx 1) rest)))))

  (declare with-suspense-v2
           ((eff:HasHtml :r) => HtmlSuspenseConfig * (SuspenseHandle -> (eff:Effect :r HtmlError :a))
            -> (eff:Effect :r HtmlError :a)))
  (define (with-suspense-v2 cfg use-fn)
    "Begin a configurable V2 DSD Suspense session with `cfg`, execute `use-fn`, and
     guarantee `html-suspense-abort` on error, defect, interruption, or incomplete exit
     (idempotent no-op when already finished via `html-suspense-finish`)."
    (eff:eff-bracket
     (html-suspense-begin-v2 cfg)
     (fn (handle _) (eff:eff-ignore (html-suspense-abort handle)))
     use-fn))

  (declare html-suspense-v2 (eff:HasHtml :r => HtmlSuspenseConfig * (List HtmlSuspenseSlotV2) -> (eff:Effect :r HtmlError String)))
  (define (html-suspense-v2 cfg slots)
    "Execute configurable V2 DSD Suspense slots concurrently with fault isolation and guaranteed abort cleanup."
    (with-suspense-v2 cfg
      (fn (handle)
        (do
          (match slots
            ((Nil) (eff:eff-unit))
            (_     (eff:eff-void (eff:all-concurrent (%build-suspense-v2-slot-effects handle 0 slots)))))
          (html-suspense-finish handle)))))

  (declare html-http-suspense-begin-v2
           (eff:HasHtml :r => U64 * HtmlSink * HtmlSink * U32 * HtmlSuspenseConfig -> (eff:Effect :r HtmlError Unit)))
  (define (html-http-suspense-begin-v2 request-id prefix-sink suffix-sink boundary-count cfg)
    (let ((sm  (shadow-root-mode->u32 (html-suspense-config-shadow-mode cfg)))
          (df  (html-suspense-config-delegates-focus? cfg))
          (cl  (html-suspense-config-clonable? cfg))
          (sr  (html-suspense-config-serializable? cfg))
          (tmo (html-suspense-config-timeout-ms cfg))
          (mb  (html-suspense-config-max-boundaries cfg))
          (pid (.sink-id prefix-sink))
          (sid (.sink-id suffix-sink)))
      (do
        (eff:require (%shadow-mode-valid? sm)
                     (HtmlInvalidArg "html-http-suspense-begin-v2: invalid shadow root mode"))
        (rt-raw <- (eff:asks-rt eff:html-handle))
        (eff:from-ffi-rt html-error-from-status rt-raw "html-http-suspense-begin-v2"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw request-id pid sid boundary-count sm df cl sr tmo mb)
                   (rt:ffi-status
                    (ffi:html-http-suspense-begin-v2
                     rt-raw request-id pid sid boundary-count
                     (ffi:make-html-suspense-config
                      :shadow-mode sm :delegates-focus df :clonable cl
                      :serializable sr :timeout-ms tmo :max-boundaries mb)))))))))

  (declare with-http-suspense-v2
           ((eff:HasHtml :r) => U64 * HtmlSink * HtmlSink * U32 * HtmlSuspenseConfig
            * (U64 -> (eff:Effect :r HtmlError :a))
            -> (eff:Effect :r HtmlError :a)))
  (define (with-http-suspense-v2 request-id prefix-sink suffix-sink boundary-count cfg use-fn)
    "Begin an HTTP-streamed out-of-order V2 HTML5 DSD Suspense response on `request-id`
     with `cfg`, execute `use-fn`, and guarantee `html-http-suspense-abort` on error, defect,
     interruption, or incomplete exit (idempotent no-op when all slots already settled)."
    (eff:eff-bracket
     (do
       (html-http-suspense-begin-v2 request-id prefix-sink suffix-sink boundary-count cfg)
       (eff:eff-succeed request-id))
     (fn (req-id _)
       (eff:eff-ignore (html-http-suspense-abort req-id)))
     use-fn))

  (declare html-http-suspense-resolve-slot-v2
           (eff:HasHtml :r => U64 * String * HtmlSink * SlotFaultKind -> (eff:Effect :r HtmlError Boolean)))
  (define (html-http-suspense-resolve-slot-v2 request-id slot-name chunk-sink fault-kind)
    (let ((cid (.sink-id chunk-sink))
          (fk  (slot-fault-kind->u32 fault-kind)))
      (do
        (eff:require-non-empty slot-name
                               (HtmlInvalidArg "html-http-suspense-resolve-slot-v2: slot-name must not be empty"))
        (rt-raw <- (eff:asks-rt eff:html-handle))
        (eff:from-ffi-rt html-error-from-status rt-raw "html-http-suspense-resolve-slot-v2"
          (fn () (lisp (-> (Result I32 Boolean)) (rt-raw request-id slot-name cid fk)
                   (rt:ffi-result
                    (ffi:html-http-suspense-resolve-slot-v2 rt-raw request-id slot-name cid fk))))))))

  ;; 5. Single-tree `ProgressivePage` streaming
  (declare html-progressive-begin (eff:HasHtml :r => U64 * HtmlSink -> (eff:Effect :r HtmlError ProgressiveHandle)))
  (define (html-progressive-begin request-id shell-sink)
    (let ((ssid (.sink-id shell-sink)))
      (do
        (rt-h <- (eff:eff-asks eff:html-handle))
        (let rt-raw = (eff:runtime-handle-raw rt-h))
        (sid <- (eff:from-ffi-rt html-error-from-status rt-raw "html-progressive-begin"
                  (fn () (lisp (-> (Result I32 U64)) (rt-raw request-id ssid)
                           (rt:ffi-result (ffi:html-progressive-begin rt-raw request-id ssid))))))
        (eff:eff-succeed (ProgressiveHandle rt-h sid)))))

  (declare html-progressive-emit-outlet (ProgressiveHandle * HtmlSink -> (eff:Effect :r HtmlError Unit)))
  (define (html-progressive-emit-outlet handle chunk-sink)
    (let ((rt-raw (eff:runtime-handle-raw (.progressive-rt handle)))
          (sid    (.progressive-stream-id handle))
          (cid    (.sink-id chunk-sink)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-progressive-emit-outlet"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid cid)
                 (rt:ffi-status (ffi:html-progressive-emit-outlet rt-raw sid cid)))))))

  (declare html-progressive-finish (ProgressiveHandle -> (eff:Effect :r HtmlError Unit)))
  (define (html-progressive-finish handle)
    (let ((rt-raw (eff:runtime-handle-raw (.progressive-rt handle)))
          (sid    (.progressive-stream-id handle)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-progressive-finish"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid)
                 (rt:ffi-status (ffi:html-progressive-finish rt-raw sid)))))))

  (declare html-progressive-abort (ProgressiveHandle -> (eff:Effect :r HtmlError Unit)))
  (define (html-progressive-abort handle)
    (let ((rt-raw (eff:runtime-handle-raw (.progressive-rt handle)))
          (sid    (.progressive-stream-id handle)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-progressive-abort"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid)
                 (rt:ffi-status (ffi:html-progressive-abort rt-raw sid)))))))

  (declare %emit-progressive-chunks
           (eff:HasHtml :r => ProgressiveHandle * (List (HtmlSink -> (eff:Effect :r HtmlError Unit)))
            -> (eff:Effect :r HtmlError Unit)))
  (define (%emit-progressive-chunks handle chunks)
    (match chunks
      ((Nil) (eff:eff-unit))
      ((Cons render-fn rest)
       (do
         (with-html-sink
           (fn (cs)
             (do
               (render-fn cs)
               (html-progressive-emit-outlet handle cs))))
         (%emit-progressive-chunks handle rest)))))

  (declare with-progressive
           ((eff:HasHtml :r) => U64 * HtmlSink * (ProgressiveHandle -> (eff:Effect :r HtmlError :a))
            -> (eff:Effect :r HtmlError :a)))
  (define (with-progressive request-id shell-sink use-fn)
    "Open a single-tree `ProgressivePage` stream on `request-id` from `shell-sink`, run
     `use-fn` with the `ProgressiveHandle`, finish the balanced closing suffix via
     `html-progressive-finish` when `use-fn` succeeds, and guarantee `html-progressive-abort`
     on any error, defect, interruption, or incomplete exit (idempotent no-op when already finished)."
    (eff:eff-bracket
     (html-progressive-begin request-id shell-sink)
     (fn (h _) (eff:eff-ignore (html-progressive-abort h)))
     (fn (h)
       (do
         (res <- (use-fn h))
         (html-progressive-finish h)
         (eff:eff-succeed res)))))

  (declare html-progressive-page
           (eff:HasHtml :r => U64 * (HtmlSink -> (eff:Effect :r HtmlError Unit))
            * (List (HtmlSink -> (eff:Effect :r HtmlError Unit)))
            -> (eff:Effect :r HtmlError Unit)))
  (define (html-progressive-page request-id shell-fn outlet-chunks)
    "Stream a single-tree `ProgressivePage` split at `html-stream-outlet`, aborting cleanly on failure."
    (with-html-sink
      (fn (shell-sink)
        (do
          (shell-fn shell-sink)
          (with-progressive request-id shell-sink
            (fn (h) (%emit-progressive-chunks h outlet-chunks)))))))

  ;; 6. Datastar v1 V2 (`patch_elements_v2`, `patch_signals_v2`, `remove_elements`)
  (declare datastar-patch-elements-v2 (HtmlSink * DatastarPatchOptions -> (eff:Effect :r HtmlError String)))
  (define (datastar-patch-elements-v2 sink opts)
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (mode-c (datastar-mode-code (datastar-patch-options-mode opts)))
          (vt     (datastar-patch-options-use-view-transition? opts))
          (oim    (datastar-patch-options-only-if-missing? opts))
          (sel    (datastar-patch-options-selector opts))
          (eid    (datastar-patch-options-event-id opts))
          (imp    (datastar-patch-options-if-missing-policy opts)))
      (do
        (eff:require (%ds-mode-valid? mode-c)
                     (HtmlInvalidArg "datastar-patch-elements-v2: invalid Datastar patch mode"))
        (eff:require (%str-byte-codes-sse-line-safe? sel)
                     (HtmlProtocolError "datastar-patch-elements-v2: unsafe selector rejected by ACL2 html-sec-sse-line-safe-p"))
        (eff:require (%str-byte-codes-sse-line-safe? eid)
                     (HtmlProtocolError "datastar-patch-elements-v2: unsafe event-id rejected by ACL2 html-sec-sse-line-safe-p"))
        (eff:eff-uninterruptible
         (do
           (sse <- (eff:from-ffi-rt html-error-from-status rt-raw "datastar-patch-elements-v2"
                     (fn () (lisp (-> (Result I32 String)) (rt-raw sid mode-c vt oim sel eid imp)
                              (rt:ffi-result
                               (ffi:html-datastar-patch-elements-v2
                                rt-raw
                                (ffi:make-datastar-patch-options
                                 :mode mode-c :use-view-transition vt :only-if-missing oim
                                 :selector sel :event-id eid :if-missing-policy imp)
                                sid))))))
           (eff:ref-set (.sink-released sink) True)
           (eff:eff-succeed sse))))))

  (declare datastar-patch-signals-v2
           ((eff:HasHtml :r) (eff:JsonEncode :a) => :a * Boolean * String -> (eff:Effect :r HtmlError String)))
  (define (datastar-patch-signals-v2 signals only-if-missing? event-id)
    (do
      (eff:require (%str-byte-codes-sse-line-safe? event-id)
                   (HtmlProtocolError "datastar-patch-signals-v2: unsafe event-id rejected by ACL2 html-sec-sse-line-safe-p"))
      (rt-h <- (eff:eff-asks eff:html-handle))
      (let rt-raw = (eff:runtime-handle-raw rt-h))
      (encoded-json <- (%encode-json-on rt-h signals))
      (eff:from-ffi-rt html-error-from-status rt-raw "datastar-patch-signals-v2"
        (fn () (lisp (-> (Result I32 String)) (rt-raw encoded-json only-if-missing? event-id)
                 (rt:ffi-result
                  (ffi:html-datastar-patch-signals-v2
                   rt-raw encoded-json :only-if-missing only-if-missing? :event-id event-id)))))))

  (declare datastar-remove-elements (eff:HasHtml :r => String * String -> (eff:Effect :r HtmlError String)))
  (define (datastar-remove-elements selector event-id)
    (do
      (eff:require-non-empty selector
                             (HtmlInvalidArg "datastar-remove-elements: selector must not be empty"))
      (eff:require (%str-byte-codes-sse-line-safe? selector)
                   (HtmlProtocolError "datastar-remove-elements: unsafe selector rejected by ACL2 html-sec-sse-line-safe-p"))
      (eff:require (%str-byte-codes-sse-line-safe? event-id)
                   (HtmlProtocolError "datastar-remove-elements: unsafe event-id rejected by ACL2 html-sec-sse-line-safe-p"))
      (rt-raw <- (eff:asks-rt eff:html-handle))
      (eff:from-ffi-rt html-error-from-status rt-raw "datastar-remove-elements"
        (fn () (lisp (-> (Result I32 String)) (rt-raw selector event-id)
                 (rt:ffi-result (ffi:html-datastar-remove-elements rt-raw selector :event-id event-id))))))))

;; Capability-Typed `effect_html::builder::HtmlBuilder<CAPS>` ------------------

(eff:def-const +html-cap-none+ :u32
  (lisp (-> U32) () ffi:+mandrill-html-cap-none+)
  "Pure inert HTML rendering capability bitmask (`HTML_CAP_NONE`)."
  :export cl:nil)

(eff:def-const +html-cap-nonce+ :u32
  (lisp (-> U32) () ffi:+mandrill-html-cap-nonce+)
  "CSP per-response nonce emission capability bit (`HTML_CAP_NONCE`)."
  :export cl:nil)

(eff:def-const +html-cap-locale+ :u32
  (lisp (-> U32) () ffi:+mandrill-html-cap-locale+)
  "Request locale access capability bit (`HTML_CAP_LOCALE`)."
  :export cl:nil)

(eff:def-const +html-cap-csrf+ :u32
  (lisp (-> U32) () ffi:+mandrill-html-cap-csrf+)
  "CSRF hidden input emission capability bit (`HTML_CAP_CSRF`)."
  :export cl:nil)

(eff:def-const +html-cap-datastar+ :u32
  (lisp (-> U32) () ffi:+mandrill-html-cap-datastar+)
  "Datastar reactive attribute emission capability bit (`HTML_CAP_DATASTAR`)."
  :export cl:nil)

(eff:def-const +html-cap-all+ :u32
  (lisp (-> U32) () ffi:+mandrill-html-cap-all+)
  "Combined request capability bitmask (`HTML_CAP_ALL`)."
  :export cl:nil)

(eff:def-record HtmlBuilder ()
  (:builder-caps       :u32    :accessor html-builder-caps)
  (:builder-nonce      :string :accessor %html-builder-nonce-val)
  (:builder-locale     :string :accessor %html-builder-locale-val)
  (:builder-csrf-field :string :accessor %html-builder-csrf-field-val)
  (:builder-csrf-token :string :accessor %html-builder-csrf-token-val))

(coalton-toplevel

  (declare %cap-bit-set? (U32 * U32 -> Boolean))
  (define (%cap-bit-set? mask bit)
    (lisp (-> Boolean) (mask bit)
      (cl:if (cl:zerop (cl:logand mask bit)) coalton:False coalton:True)))

  (declare inert-html (Void -> HtmlBuilder))
  (define (inert-html)
    "Construct an inert `HtmlBuilder` carrying zero capabilities (`+html-cap-none+`)."
    (HtmlBuilder +html-cap-none+ "" "" "" ""))

  (declare html-builder-with-nonce (String -> HtmlBuilder))
  (define (html-builder-with-nonce nonce)
    "Construct an `HtmlBuilder` carrying strictly `+html-cap-nonce+`."
    (HtmlBuilder +html-cap-nonce+ nonce "" "" ""))

  (declare html-builder-with-locale (String -> HtmlBuilder))
  (define (html-builder-with-locale locale)
    "Construct an `HtmlBuilder` carrying strictly `+html-cap-locale+`."
    (HtmlBuilder +html-cap-locale+ "" locale "" ""))

  (declare html-builder-with-csrf (String * String -> HtmlBuilder))
  (define (html-builder-with-csrf field-name token)
    "Construct an `HtmlBuilder` carrying strictly `+html-cap-csrf+`."
    (HtmlBuilder +html-cap-csrf+ "" "" field-name token))

  (declare html-builder-with-datastar (Void -> HtmlBuilder))
  (define (html-builder-with-datastar)
    "Construct an `HtmlBuilder` carrying strictly `+html-cap-datastar+`."
    (HtmlBuilder +html-cap-datastar+ "" "" "" ""))

  (declare html-builder-full (String * String * String * String -> HtmlBuilder))
  (define (html-builder-full nonce locale csrf-field csrf-token)
    "Construct a full-capability `HtmlBuilder` (`+html-cap-all+`)."
    (HtmlBuilder +html-cap-all+ nonce locale csrf-field csrf-token))

  (declare html-builder-check-caps (U32 * U32 -> (Result HtmlError Boolean)))
  (define (html-builder-check-caps caps required-caps)
    "Verify `required-caps ⊆ caps` via Rust `effect_html::builder` capability bitmask rules."
    (let ((mk-err (the (I32 * String -> HtmlError) html-error-from-status)))
      (lisp (-> (Result HtmlError Boolean)) (caps required-caps mk-err)
        (cl:multiple-value-bind (st allowed-p) (ffi:html-builder-check-caps caps required-caps)
          (cl:if (cl:zerop st)
                 (rt:make-result-ok (cl:if allowed-p coalton:True coalton:False))
                 (rt:make-result-err (coalton:call-coalton-function mk-err st "html-builder-check-caps")))))))

  (declare html-builder-narrow (HtmlBuilder * U32 -> (Result HtmlError HtmlBuilder)))
  (define (html-builder-narrow builder sub-caps)
    "Covariantly narrow `builder` capabilities to `sub-caps` (`sub-caps ⊆ caps`); rejects widening."
    (match (html-builder-check-caps (html-builder-caps builder) sub-caps)
      ((Err e) (Err e))
      ((Ok allowed?)
       (if allowed?
           (Ok (HtmlBuilder
                sub-caps
                (if (%cap-bit-set? sub-caps +html-cap-nonce+) (%html-builder-nonce-val builder) "")
                (if (%cap-bit-set? sub-caps +html-cap-locale+) (%html-builder-locale-val builder) "")
                (if (%cap-bit-set? sub-caps +html-cap-csrf+) (%html-builder-csrf-field-val builder) "")
                (if (%cap-bit-set? sub-caps +html-cap-csrf+) (%html-builder-csrf-token-val builder) "")))
           (Err (HtmlMissingCapability "html-builder-narrow: cannot widen HtmlBuilder capabilities"))))))

  (declare html-builder-nonce (HtmlBuilder -> (Result HtmlError String)))
  (define (html-builder-nonce builder)
    "Read the active CSP nonce from `builder`; rejects when `+html-cap-nonce+` is absent or empty."
    (match (html-builder-check-caps (html-builder-caps builder) +html-cap-nonce+)
      ((Err e) (Err e))
      ((Ok allowed?)
       (if allowed?
           (let ((nonce (%html-builder-nonce-val builder)))
             (if (eff:str-empty? nonce)
                 (Err (HtmlProtocolError "html-builder-nonce: empty CSP nonce"))
                 (Ok nonce)))
           (Err (HtmlMissingCapability "html-builder-nonce: requires +html-cap-nonce+"))))))

  (declare html-builder-locale (HtmlBuilder -> (Result HtmlError String)))
  (define (html-builder-locale builder)
    "Read the active request locale from `builder`; rejects when `+html-cap-locale+` is absent or empty."
    (match (html-builder-check-caps (html-builder-caps builder) +html-cap-locale+)
      ((Err e) (Err e))
      ((Ok allowed?)
       (if allowed?
           (let ((locale (%html-builder-locale-val builder)))
             (if (eff:str-empty? locale)
                 (Err (HtmlProtocolError "html-builder-locale: empty locale"))
                 (Ok locale)))
           (Err (HtmlMissingCapability "html-builder-locale: requires +html-cap-locale+"))))))

  (declare html-builder-inert-text (HtmlSink * String -> (eff:Effect :r HtmlError Unit)))
  (define (html-builder-inert-text sink text)
    "Write escaped inert text into `sink` via Rust `effect_html::builder::inert_html()`."
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-builder-inert-text"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid text)
                 (rt:ffi-status (ffi:html-builder-inert-text rt-raw sid text)))))))

  (declare html-builder-csp-nonce-meta (HtmlSink * HtmlBuilder -> (eff:Effect :r HtmlError Unit)))
  (define (html-builder-csp-nonce-meta sink builder)
    "Render `HtmlBuilder::csp_nonce_meta()` into `sink` (requires `+html-cap-nonce+`)."
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (caps   (html-builder-caps builder))
          (nonce  (%html-builder-nonce-val builder)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-builder-csp-nonce-meta"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid caps nonce)
                 (rt:ffi-status (ffi:html-builder-csp-nonce-meta rt-raw sid caps nonce)))))))

  (declare html-builder-script-src (HtmlSink * HtmlBuilder * String * Boolean * Boolean -> (eff:Effect :r HtmlError Unit)))
  (define (html-builder-script-src sink builder src module? defer?)
    "Render `HtmlBuilder::script_src()` into `sink` (requires `+html-cap-nonce+`)."
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (caps   (html-builder-caps builder))
          (nonce  (%html-builder-nonce-val builder)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-builder-script-src"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid caps nonce src module? defer?)
                 (rt:ffi-status (ffi:html-builder-script-src rt-raw sid caps nonce src
                                                             :module-p module? :defer-p defer?)))))))

  (declare html-builder-inline-script (HtmlSink * HtmlBuilder * String -> (eff:Effect :r HtmlError Unit)))
  (define (html-builder-inline-script sink builder code)
    "Render `HtmlBuilder::inline_script()` into `sink` (requires `+html-cap-nonce+`)."
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (caps   (html-builder-caps builder))
          (nonce  (%html-builder-nonce-val builder)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-builder-inline-script"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid caps nonce code)
                 (rt:ffi-status (ffi:html-builder-inline-script rt-raw sid caps nonce code)))))))

  (declare html-builder-inline-style (HtmlSink * HtmlBuilder * String -> (eff:Effect :r HtmlError Unit)))
  (define (html-builder-inline-style sink builder css)
    "Render `HtmlBuilder::inline_style()` into `sink` (requires `+html-cap-nonce+`)."
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (caps   (html-builder-caps builder))
          (nonce  (%html-builder-nonce-val builder)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-builder-inline-style"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid caps nonce css)
                 (rt:ffi-status (ffi:html-builder-inline-style rt-raw sid caps nonce css)))))))

  (declare html-builder-csrf-hidden-input (HtmlSink * HtmlBuilder -> (eff:Effect :r HtmlError Unit)))
  (define (html-builder-csrf-hidden-input sink builder)
    "Render `HtmlBuilder::csrf_hidden_input()` into `sink` (requires `+html-cap-csrf+`)."
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (caps   (html-builder-caps builder))
          (field  (%html-builder-csrf-field-val builder))
          (token  (%html-builder-csrf-token-val builder)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-builder-csrf-hidden-input"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid caps field token)
                 (rt:ffi-status (ffi:html-builder-csrf-hidden-input rt-raw sid caps field token)))))))

  (declare html-builder-write-locale (HtmlSink * HtmlBuilder -> (eff:Effect :r HtmlError Unit)))
  (define (html-builder-write-locale sink builder)
    "Write escaped `HtmlBuilder::locale()` into `sink` (requires `+html-cap-locale+`)."
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (caps   (html-builder-caps builder))
          (locale (%html-builder-locale-val builder)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-builder-write-locale"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid caps locale)
                 (rt:ffi-status (ffi:html-builder-write-locale rt-raw sid caps locale)))))))

  (declare html-builder-datastar-on (HtmlSink * HtmlBuilder * String * String -> (eff:Effect :r HtmlError Unit)))
  (define (html-builder-datastar-on sink builder event expr)
    "Emit `HtmlBuilder::datastar_on(event, expr)` onto the open tag of `sink` (requires `+html-cap-datastar+`)."
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (caps   (html-builder-caps builder)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-builder-datastar-on"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid caps event expr)
                 (rt:ffi-status (ffi:html-builder-datastar-on rt-raw sid caps event expr)))))))

  (declare html-builder-datastar-bind (HtmlSink * HtmlBuilder * String -> (eff:Effect :r HtmlError Unit)))
  (define (html-builder-datastar-bind sink builder signal)
    "Emit `HtmlBuilder::datastar_bind(signal)` onto the open tag of `sink` (requires `+html-cap-datastar+`)."
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (caps   (html-builder-caps builder)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-builder-datastar-bind"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid caps signal)
                 (rt:ffi-status (ffi:html-builder-datastar-bind rt-raw sid caps signal)))))))

  (declare html-builder-datastar-signals (HtmlSink * HtmlBuilder * String -> (eff:Effect :r HtmlError Unit)))
  (define (html-builder-datastar-signals sink builder json)
    "Emit `HtmlBuilder::datastar_signals(json)` onto the open tag of `sink` (requires `+html-cap-datastar+`)."
    (let ((rt-raw (eff:runtime-handle-raw (.sink-rt sink)))
          (sid    (.sink-id sink))
          (caps   (html-builder-caps builder)))
      (eff:from-ffi-rt html-error-from-status rt-raw "html-builder-datastar-signals"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw sid caps json)
                 (rt:ffi-status (ffi:html-builder-datastar-signals rt-raw sid caps json))))))))
