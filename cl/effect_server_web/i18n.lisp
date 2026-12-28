;;;; cl/effect_server_web/i18n.lisp
;;;;
;;;; Runtime `PinnedCatalog` + `LocalizedCatalog` backed by Rust
;;;; `crates/effect_server_web` (`mandrill-ffi:web-i18n-*`), including file-backed
;;;; JSON directory loading, atomic stage+publish, request-pinned generation IDs,
;;;; typed `I18nParamValue` argument coercion, and parameterized `{arg}` formatting.

(in-package #:effect-server-web)

;; `LocalizedTranslation` & request-pinned `PinnedCatalog` ---------------------

(eff:def-record LocalizedTranslation (:prefix localized :eq cl:t)
  (:locale :string)
  (:text   :string))

(eff:def-record PinnedCatalog (:prefix pinned-catalog :make make-pinned-catalog)
  (:runtime         eff:RuntimeHandle)
  (:generation-id   :u64)
  (:accept-language :string))

(coalton-toplevel

  ;; Typed `{arg}` value coercion for `web:translate` --------------------------

  (define-class (I18nParamValue :a)
    (i18n-param->string (:a -> String)))

  (define-instance (I18nParamValue String)  (define (i18n-param->string s) s))
  (define-instance (I18nParamValue Boolean) (define (i18n-param->string b) (if b "true" "false")))
  (define-instance (I18nParamValue I64)     (define (i18n-param->string n) (eff:i64->string n)))
  (define-instance (I18nParamValue U64)     (define (i18n-param->string n) (eff:u64->string n)))
  (define-instance (I18nParamValue UFix)    (define (i18n-param->string n) (eff:ufix->string n)))
  (define-instance (I18nParamValue I32)     (define (i18n-param->string n) (lisp (-> String) (n) (cl:format cl:nil "~D" n))))
  (define-instance (I18nParamValue U32)     (define (i18n-param->string n) (lisp (-> String) (n) (cl:format cl:nil "~D" n))))
  (define-instance (I18nParamValue IFix)    (define (i18n-param->string n) (lisp (-> String) (n) (cl:format cl:nil "~D" n))))
  (define-instance (I18nParamValue Integer) (define (i18n-param->string n) (lisp (-> String) (n) (cl:format cl:nil "~D" n))))

  ;; Low-level runtime helpers invoking `mandrill-ffi:web-i18n-*` --------------

  (define (%i18n-ffi ctx f)
    (do
      (rt-raw <- (eff:asks-rt eff:i18n-handle))
      (eff:from-ffi-rt web-error-from-status rt-raw ctx (fn () (f rt-raw)))))

  (declare %translate-with-raw
           (eff:RawVal * U64 * String * String * (List (Tuple String String))
            -> (eff:Effect :r WebError LocalizedTranslation)))
  (define (%translate-with-raw rt-raw gen-id accept-language key arg-pairs)
    (let ((cl-args (eff:pairs->cl-alist arg-pairs)))
      (do
        (eff:require-non-empty key (WebInvalidArg "i18n-translate: key must not be empty"))
        (eff:from-ffi-rt web-error-from-status rt-raw "web-i18n-translate-args"
          (fn ()
            (let ((mk LocalizedTranslation))
              (lisp (-> (Result I32 LocalizedTranslation)) (rt-raw gen-id accept-language key cl-args mk)
                (cl:multiple-value-bind (st loc txt)
                    (ffi:web-i18n-translate-args rt-raw accept-language key cl-args
                                                 :generation-id gen-id)
                  (cl:if (cl:zerop st)
                         (rt:make-result-ok (coalton:call-coalton-function mk (cl:or loc "") (cl:or txt "")))
                         (rt:make-result-err st))))))))))

  ;; `LocalizedCatalog` typeclass ----------------------------------------------

  (define-class (LocalizedCatalog :c)
    (catalog-accept-language (:c -> String))
    (catalog-translate (:c * String -> (eff:Effect :r WebError LocalizedTranslation)))
    (catalog-translate-args (:c * String * (List (Tuple String String)) -> (eff:Effect :r WebError LocalizedTranslation))))

  (define-instance (LocalizedCatalog PinnedCatalog)
    (define (catalog-accept-language pc) (.accept-language pc))
    (define (catalog-translate pc key)
      (%translate-with-raw (eff:runtime-handle-raw (.runtime pc)) (.generation-id pc) (.accept-language pc) key Nil))
    (define (catalog-translate-args pc key arg-pairs)
      (%translate-with-raw (eff:runtime-handle-raw (.runtime pc)) (.generation-id pc) (.accept-language pc) key arg-pairs)))

  ;; `HasI18n` capability effects ----------------------------------------------

  (declare i18n-register ((eff:HasI18n :r) => String * String * String -> (eff:Effect :r WebError Unit)))
  (define (i18n-register locale key message)
    (do
      (eff:require-non-empty locale (WebInvalidArg "i18n-register: locale must not be empty"))
      (eff:require-non-empty key (WebInvalidArg "i18n-register: key must not be empty"))
      (%i18n-ffi "web-i18n-register"
        (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw locale key message)
                       (rt:ffi-status (ffi:web-i18n-register rt-raw locale key message)))))))

  (declare i18n-register-catalog ((eff:HasI18n :r) => eff:RawVal -> (eff:Effect :r WebError UFix)))
  (define (i18n-register-catalog catalog-spec)
    "Load a `def-i18n-catalog` atomically into Rust: single `mandrill_web_i18n_load_dir` for
     `:dir`-backed JSON catalogs, or staged batch + single `mandrill_web_i18n_publish` for inline catalogs."
    (%i18n-ffi "web-i18n-register-catalog"
      (fn (rt-raw)
        (lisp (-> (Result I32 UFix)) (rt-raw catalog-spec)
          (cl:let* ((spec (cl:if (web-int:i18n-catalog-spec-p catalog-spec)
                                 catalog-spec
                                 (web-int:find-i18n-catalog catalog-spec)))
                    (dir  (cl:and spec (web-int:i18n-catalog-spec-dir spec))))
            (cl:if dir
                   (cl:multiple-value-bind (st _gen cnt)
                       (ffi:web-i18n-load-dir rt-raw dir)
                     (cl:declare (cl:ignore _gen))
                     (rt:ffi-result (cl:values st cnt)))
                   (rt:ffi-result
                    (cl:block stage-batch
                      (cl:let ((count 0))
                        (cl:dolist (triple (web-int:i18n-catalog-entries spec))
                          (cl:let ((st (ffi:web-i18n-stage rt-raw (cl:first triple) (cl:second triple) (cl:third triple))))
                            (cl:unless (cl:zerop st) (cl:return-from stage-batch (cl:values st count)))
                            (cl:incf count)))
                        (cl:multiple-value-bind (pub-st _gen) (ffi:web-i18n-publish rt-raw)
                          (cl:declare (cl:ignore _gen))
                          (cl:values pub-st count)))))))))))

  (declare i18n-pin-catalog ((eff:HasI18n :r) => String -> (eff:Effect :r WebError PinnedCatalog)))
  (define (i18n-pin-catalog accept-language)
    "Pin the active Rust i18n catalog generation + negotiated locale ONCE per request."
    (do
      (rt-h <- (eff:eff-asks eff:i18n-handle))
      (let rt-raw = (eff:runtime-handle-raw rt-h))
      (let mk = (fn (gen-id resolved) (PinnedCatalog rt-h gen-id resolved)))
      (eff:from-ffi-rt web-error-from-status rt-raw "web-i18n-pin-request"
        (fn ()
          (lisp (-> (Result I32 PinnedCatalog)) (rt-raw accept-language mk)
            (cl:multiple-value-bind (st gen-id resolved)
                (ffi:web-i18n-pin-request rt-raw :accept-language accept-language)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (coalton:call-coalton-function mk gen-id (cl:or resolved accept-language)))
                     (rt:make-result-err st))))))))

  (declare i18n-translate ((eff:HasI18n :r) => String * String -> (eff:Effect :r WebError LocalizedTranslation)))
  (define (i18n-translate accept-language key)
    (do
      (eff:require-non-empty key (WebInvalidArg "i18n-translate: key must not be empty"))
      (rt-raw <- (eff:asks-rt eff:i18n-handle))
      (eff:from-ffi-rt web-error-from-status rt-raw "web-i18n-translate"
        (fn ()
          (let ((mk LocalizedTranslation))
            (lisp (-> (Result I32 LocalizedTranslation)) (rt-raw accept-language key mk)
              (cl:multiple-value-bind (st loc txt)
                  (ffi:web-i18n-translate rt-raw accept-language key)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok (coalton:call-coalton-function mk (cl:or loc "") (cl:or txt "")))
                       (rt:make-result-err st)))))))))

  (declare i18n-translate-args
           ((eff:HasI18n :r) => String * String * (List (Tuple String String))
            -> (eff:Effect :r WebError LocalizedTranslation)))
  (define (i18n-translate-args accept-language key arg-pairs)
    (do
      (rt-raw <- (eff:asks-rt eff:i18n-handle))
      (%translate-with-raw rt-raw 0 accept-language key arg-pairs))))

(cl:defmacro register-i18n-catalog (catalog-sym)
  "Register a compile-time `def-i18n-catalog` symbol into Rust with ZERO `(lisp ...)` boilerplate:
     (web:register-i18n-catalog *cafe-i18n*)"
  (cl:unless (cl:and (cl:symbolp catalog-sym) (cl:not (cl:keywordp catalog-sym)))
    (cl:error "web:register-i18n-catalog expects a catalog symbol defined by def-i18n-catalog, got ~S"
              catalog-sym))
  `(i18n-register-catalog (coalton:lisp (coalton:-> eff:RawVal) () ,catalog-sym)))

(cl:defmacro translate (pinned-catalog key cl:&rest arg-plist)
  "Data-driven Clojure-style parameterized translation on a `PinnedCatalog`, coercing
   literal integers/booleans at macroexpansion time and dynamic values via `I18nParamValue`:
     (web:translate pinned-fr :order-summary :name \"Barista\" :count 3)"
  (cl:unless (cl:evenp (cl:length arg-plist))
    (cl:error "web:translate expects key/value pairs after KEY, got ~S" arg-plist))
  (cl:let ((k-str (cl:if (cl:keywordp key)
                         (cl:string-downcase (cl:symbol-name key))
                         key)))
    (cl:if (cl:null arg-plist)
           `(catalog-translate ,pinned-catalog ,k-str)
           `(catalog-translate-args
             ,pinned-catalog ,k-str
             (coalton:make-list
              ,@(cl:loop :for (pk pv) :on arg-plist :by #'cl:cddr
                         :collect `(coalton-prelude:Tuple
                                    ,(cl:if (cl:keywordp pk)
                                            (cl:string-downcase (cl:symbol-name pk))
                                            pk)
                                    ,(cl:cond
                                       ((cl:stringp pv)  pv)
                                       ((cl:integerp pv) (cl:format cl:nil "~D" pv))
                                       ((cl:or (cl:eq pv cl:t)
                                               (cl:eq pv 'coalton:True)
                                               (cl:and (cl:symbolp pv) (cl:string= (cl:symbol-name pv) "T")))
                                        "true")
                                       ((cl:eq pv 'coalton:False) "false")
                                       (cl:t `(i18n-param->string ,pv))))))))))

;; Phase R12 / Domain 19 Bounded `CatalogLimits` & Atomic Directory Reload -----

(eff:def-enum MissingMessagePolicy (:prefix missing-message-policy
                                    :code-type :u32
                                    :code-fn missing-message-policy-code
                                    :from-code missing-message-policy-from-code
                                    :json cl:nil :sql cl:nil :html cl:nil)
  (MissingFail :fail :code ffi:+mandrill-missing-message-fail+)
  (MissingKey  :key  :code ffi:+mandrill-missing-message-key+))

(eff:def-record I18nLimitsConfig (:prefix i18n-limits :builder i18n-limits-config)
  (:max-resource-bytes :u64                 :default (effect:bytes 256 kb))
  (:max-depth          :u32                 :default 16)
  (:max-keys           :u32)
  (:max-key-bytes      :u32                 :default (effect:bytes 256 b))
  (:max-value-bytes    :u32                 :default (effect:bytes 4 kb))
  (:max-message-bytes  :u32                 :default (effect:bytes 64 kb))
  (:missing-policy     MissingMessagePolicy :default effect-server-web:MissingFail)
  (:max-generations    :u32                 :default 4)
  (:max-resources      :u32                 :default 16))

(eff:def-record I18nReloadResult (:prefix i18n-reload)
  (:generation-id :u64)
  (:entry-count   :ufix))

(coalton-toplevel

  (declare validate-i18n-limits-config (I18nLimitsConfig -> (Result WebError I18nLimitsConfig)))
  (define (validate-i18n-limits-config cfg)
    "Validate `I18nLimitsConfig` via certified ACL2 Domain 19 `validate-catalog-limits-p` and `validate-missing-message-policy-p`."
    (let ((rbytes (.max-resource-bytes cfg))
          (depth  (.max-depth cfg))
          (keys   (.max-keys cfg))
          (kbytes (.max-key-bytes cfg))
          (vbytes (.max-value-bytes cfg))
          (mbytes (.max-message-bytes cfg))
          (mpol   (missing-message-policy-code (.missing-policy cfg)))
          (gens   (.max-generations cfg))
          (res    (.max-resources cfg)))
      (let ((lims-ok (lisp (-> Boolean) (rbytes depth keys kbytes vbytes mbytes)
                       (fk:validate-catalog-limits-p rbytes depth keys kbytes vbytes mbytes)))
            (pol-ok  (lisp (-> Boolean) (mpol)
                       (fk:validate-missing-message-policy-p mpol))))
        (cond
          ((not lims-ok)
           (Err (WebInvalidConfig "web-i18n-configure-limits: all catalog resource bounds must be >= 1")))
          ((not pol-ok)
           (Err (WebInvalidConfig "web-i18n-configure-limits: invalid MissingMessagePolicy")))
          ((or (== gens 0) (== res 0))
           (Err (WebInvalidConfig "web-i18n-configure-limits: max-generations and max-resources must be >= 1")))
          (True
           (Ok cfg))))))

  (declare web-i18n-configure-limits ((eff:HasI18n :r) => I18nLimitsConfig -> (eff:Effect :r WebError Unit)))
  (define (web-i18n-configure-limits cfg)
    "Validate and apply bounded i18n `CatalogLimits`, `MissingMessagePolicy`, and generation retention."
    (do
      (valid <- (eff:eff-from-result (validate-i18n-limits-config cfg)))
      (let ((rbytes (.max-resource-bytes valid))
            (depth  (.max-depth valid))
            (keys   (.max-keys valid))
            (kbytes (.max-key-bytes valid))
            (vbytes (.max-value-bytes valid))
            (mbytes (.max-message-bytes valid))
            (mpol   (missing-message-policy-code (.missing-policy valid)))
            (gens   (.max-generations valid))
            (res    (.max-resources valid)))
        (%i18n-ffi "web-i18n-configure-limits"
          (fn (rt-raw)
            (lisp (-> (Result I32 Unit))
                  (rt-raw rbytes depth keys kbytes vbytes mbytes mpol gens res)
              (rt:ffi-status
               (ffi:web-i18n-configure-limits
                rt-raw
                (ffi:make-i18n-limits-config
                 :max-resource-bytes rbytes
                 :max-depth depth
                 :max-keys keys
                 :max-key-bytes kbytes
                 :max-value-bytes vbytes
                 :max-message-bytes mbytes
                 :missing-policy mpol
                 :max-generations gens
                 :max-resources res)))))))))

  (declare web-i18n-reload ((eff:HasI18n :r) => Void -> (eff:Effect :r WebError I18nReloadResult)))
  (define (web-i18n-reload)
    "Atomically reload the last loaded i18n directory through `CatalogRuntime::reload`."
    (%i18n-ffi "web-i18n-reload"
      (fn (rt-raw)
        (let ((mk I18nReloadResult))
          (lisp (-> (Result I32 I18nReloadResult)) (rt-raw mk)
            (cl:multiple-value-bind (st gen-id count)
                (ffi:web-i18n-reload rt-raw)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok (coalton:call-coalton-function mk gen-id count))
                     (rt:make-result-err st)))))))))
