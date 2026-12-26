;;;; cl/effect/data-ops.lisp
;;;;
;;;; Phase R10 `crates/effect` data services standing strictly on regional Rust pools:
;;;; - Regional `PreparedJsonParserPool` parser (`json-parse-ex` with ACL2 Domain 17 TLV validation)
;;;; - `Decimal` validation (`decimal-validate`)
;;;; - `JsonExactNumber` arbitrary-precision comparison & divisibility (`exact-number-compare`, `exact-number-multiple-of`)
;;;; - Draft 2020-12 JSON Schema export (`schema-export-json-schema`)
;;;; - Step-bounded `CheckedPattern` regex (`pattern-matches`)
;;;; - `effect::encoding` framing, NDJSON, & `SchemaBinary` (`frame-encode`/`decode`, `ndjson-decode`, `schema-binary-*`)
;;;; - `effect::primary_key` canonical `StableKey` encoding & validation (`KeySegment`, `primary-key-*`).

(in-package #:effect)

;; Policy Enums for Regional `PreparedJsonParserPool` -------------------------

(def-enum JsonErrorMode (:prefix json-error-mode :code-type :u32
                         :json cl:nil :sql cl:nil :html cl:nil)
  (JsonErrorFirst      :first      :code 0)
  (JsonErrorAccumulate :accumulate :code 1))

(def-enum JsonUnknownFields (:prefix json-unknown-fields :code-type :u32
                             :json cl:nil :sql cl:nil :html cl:nil)
  (JsonUnknownIgnore :ignore :code 0)
  (JsonUnknownReject :reject :code 1))

(def-enum JsonDuplicateFields (:prefix json-dup-fields :code-type :u32
                               :json cl:nil :sql cl:nil :html cl:nil)
  (JsonDupReject    :reject     :code 0)
  (JsonDupKeepFirst :keep-first :code 1)
  (JsonDupKeepLast  :keep-last  :code 2))

;; Canonical `PrimaryKey` Segment ADT -----------------------------------------

(coalton-toplevel
  (derive Eq)
  (define-type KeySegment
    "Typed segment for `primary-key-encode` mirroring `effect::KeySegmentRef`."
    (KeySegText String)
    (KeySegBinary Octets)
    (KeySegUnsigned U64)))

;; Regional `PreparedJsonParserPool` + Exact Numbers + Pattern + JSON Schema --

(coalton-toplevel

  (declare json-parse-ex
           (HasRuntime :r => String * UFix * U32 * JsonErrorMode * JsonUnknownFields * JsonDuplicateFields
            -> (Effect :r RuntimeError JsonValue)))
  (define (json-parse-ex raw-json max-bytes max-depth error-mode unknown-fields dup-fields)
    "Strictly parse JSON via Rust regional `PreparedJsonParserPool` + `ParsePolicy` and ACL2 Domain 17 TLV validation."
    (let ((em (json-error-mode-code error-mode))
          (uf (json-unknown-fields-code unknown-fields))
          (df (json-dup-fields-code dup-fields)))
      (do
        (require (> max-bytes 0) (RtInvalidConfig "json-parse-ex: max-bytes must be >= 1"))
        (require (> max-depth 0) (RtInvalidConfig "json-parse-ex: max-depth must be >= 1"))
        (rt-raw <- (asks-rt runtime-handle))
        (ast <- (from-ffi-rt runtime-error-from-status rt-raw "json-parse-ex"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw raw-json max-bytes max-depth em uf df)
                           (rt:ffi-result (rt:parse-json-ex-to-ast
                                           rt-raw raw-json max-bytes max-depth em uf df))))))
        (eff-succeed (%raw-json-to-value ast))))))

(def-ffi-effect decimal-validate ((text :string) -> :string)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "decimal-validate"
  :lisp (ffi:effect-decimal-validate rt-raw text))

(def-ffi-effect exact-number-compare ((a :string) (b :string) (max-digits :ufix) -> :i32)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "exact-number-compare"
  :validate ((require (> max-digits 0) (RtInvalidConfig "exact-number-compare: max-digits must be >= 1")))
  :lisp (ffi:effect-exact-number-compare rt-raw a b max-digits))

(def-ffi-effect exact-number-multiple-of ((val :string) (divisor :string) (max-digits :ufix) -> :bool)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "exact-number-multiple-of"
  :validate ((require (> max-digits 0) (RtInvalidConfig "exact-number-multiple-of: max-digits must be >= 1")))
  :lisp (ffi:effect-exact-number-multiple-of rt-raw val divisor max-digits))

(def-ffi-effect schema-export-json-schema
    ((kind-spec-json :string) (max-depth :ufix) (max-nodes :ufix) (max-defs :ufix) -> :string)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "schema-export-json-schema"
  :validate ((require (> max-depth 0) (RtInvalidConfig "schema-export-json-schema: max-depth must be >= 1"))
             (require (> max-nodes 0) (RtInvalidConfig "schema-export-json-schema: max-nodes must be >= 1"))
             (require (> max-defs 0)  (RtInvalidConfig "schema-export-json-schema: max-defs must be >= 1")))
  :lisp (ffi:effect-schema-export-json-schema rt-raw kind-spec-json max-depth max-nodes max-defs))

(def-ffi-effect pattern-matches
    ((pattern :string) (text :string) (max-bytes :ufix) (max-depth :ufix) (max-steps :ufix) -> :bool)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "pattern-matches"
  :validate ((require (> max-bytes 0) (RtInvalidConfig "pattern-matches: max-bytes must be >= 1"))
             (require (> max-depth 0) (RtInvalidConfig "pattern-matches: max-depth must be >= 1"))
             (require (> max-steps 0) (RtInvalidConfig "pattern-matches: max-steps must be >= 1")))
  :lisp (ffi:effect-pattern-matches rt-raw pattern text max-bytes max-depth max-steps))

;; `effect::encoding`: Framing, NDJSON, & `SchemaBinary` ----------------------

(def-ffi-effect frame-encode ((payload Octets) (max-payload :ufix) -> Octets)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "frame-encode"
  :validate ((require (> max-payload 0) (RtInvalidConfig "frame-encode: max-payload must be >= 1")))
  :lisp (ffi:effect-frame-encode rt-raw payload max-payload))

(def-ffi-effect schema-binary-encode
    ((schema-spec :string) (schema-name :string) (schema-version :u64) (json-bytes Octets) (max-bytes :ufix) -> Octets)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "schema-binary-encode"
  :validate ((require (> schema-version 0) (RtInvalidConfig "schema-binary-encode: schema-version must be >= 1"))
             (require (> max-bytes 0)      (RtInvalidConfig "schema-binary-encode: max-bytes must be >= 1")))
  :lisp (ffi:effect-schema-binary-encode rt-raw schema-spec schema-name schema-version json-bytes max-bytes))

(def-ffi-effect schema-binary-decode
    ((schema-spec :string) (schema-name :string) (schema-version :u64) (bin-bytes Octets) (max-bytes :ufix) -> :string)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "schema-binary-decode"
  :validate ((require (> schema-version 0) (RtInvalidConfig "schema-binary-decode: schema-version must be >= 1"))
             (require (> max-bytes 0)      (RtInvalidConfig "schema-binary-decode: max-bytes must be >= 1")))
  :lisp (ffi:effect-schema-binary-decode rt-raw schema-spec schema-name schema-version bin-bytes max-bytes))

(def-ffi-effect schema-binary-roundtrip
    ((schema-spec :string) (schema-name :string) (schema-version :u64) (json-bytes Octets) (max-bytes :ufix) -> :string)
  :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "schema-binary-roundtrip"
  :validate ((require (> schema-version 0) (RtInvalidConfig "schema-binary-roundtrip: schema-version must be >= 1"))
             (require (> max-bytes 0)      (RtInvalidConfig "schema-binary-roundtrip: max-bytes must be >= 1")))
  :lisp (ffi:effect-schema-binary-roundtrip rt-raw schema-spec schema-name schema-version json-bytes max-bytes))

(def-ffi-effect primary-key-validate ((domain :string) (encoded Octets) -> :unit)
  :cap HasRuntime :handle runtime-handle :status cl:t
  :err RuntimeError :err-fn runtime-error-from-status :ctx "primary-key-validate"
  :lisp (ffi:effect-primary-key-validate rt-raw domain encoded))

(coalton-toplevel

  (declare %unpack-byte-frames-list (Octets -> (Result RuntimeError (List Octets))))
  (define (%unpack-byte-frames-list packed)
    (match (lisp (-> (Result String (List Octets))) (packed)
             (cl:handler-case
                 (rt:make-result-ok (ffi:unpack-byte-frames packed))
               (cl:error (c)
                 (rt:make-result-err (cl:princ-to-string c)))))
      ((Ok xs)   (Ok xs))
      ((Err msg) (Err (RtProtocolError msg)))))

  (declare frame-decode (HasRuntime :r => Octets * UFix -> (Effect :r RuntimeError (List Octets))))
  (define (frame-decode framed-bytes max-payload)
    "Decode length-prefixed frames via `effect::encoding::FrameDecoder`."
    (do
      (require (> max-payload 0) (RtInvalidConfig "frame-decode: max-payload must be >= 1"))
      (rt-raw <- (asks-rt runtime-handle))
      (packed <- (from-ffi-rt runtime-error-from-status rt-raw "frame-decode"
                   (fn () (lisp (-> (Result I32 Octets)) (rt-raw framed-bytes max-payload)
                            (rt:ffi-result (ffi:effect-frame-decode rt-raw framed-bytes max-payload))))))
      (eff-from-result (%unpack-byte-frames-list packed))))

  (declare ndjson-decode (HasRuntime :r => Octets * UFix * Boolean * Boolean * Boolean -> (Effect :r RuntimeError (List Octets))))
  (define (ndjson-decode raw-bytes max-line accept-crlf? skip-blank? accept-eof?)
    "Decode NDJSON lines via `effect::encoding::NdjsonDecoder`."
    (let ((flags (lisp (-> U32) (accept-crlf? skip-blank? accept-eof?)
                   (cl:logior (cl:if accept-crlf? 1 0)
                              (cl:if skip-blank? 2 0)
                              (cl:if accept-eof? 4 0)))))
      (do
        (require (> max-line 0) (RtInvalidConfig "ndjson-decode: max-line must be >= 1"))
        (rt-raw <- (asks-rt runtime-handle))
        (packed <- (from-ffi-rt runtime-error-from-status rt-raw "ndjson-decode"
                     (fn () (lisp (-> (Result I32 Octets)) (rt-raw raw-bytes max-line flags)
                              (rt:ffi-result (ffi:effect-ndjson-decode rt-raw raw-bytes max-line flags))))))
        (eff-from-result (%unpack-byte-frames-list packed)))))

  (declare %key-segments->cl ((List KeySegment) -> RawVal))
  (define (%key-segments->cl segs)
    (match segs
      ((Nil) (lisp (-> RawVal) () cl:nil))
      ((Cons head rest)
       (let ((tail-raw (%key-segments->cl rest)))
         (match head
           ((KeySegText s)     (lisp (-> RawVal) (s tail-raw) (cl:cons (cl:list :text s) tail-raw)))
           ((KeySegBinary b)   (lisp (-> RawVal) (b tail-raw) (cl:cons (cl:list :binary b) tail-raw)))
           ((KeySegUnsigned u) (lisp (-> RawVal) (u tail-raw) (cl:cons (cl:list :unsigned u) tail-raw))))))))

  (declare primary-key-encode (HasRuntime :r => String * String * (List KeySegment) -> (Effect :r RuntimeError Octets)))
  (define (primary-key-encode domain namespace segments)
    "Encode a canonical stable primary key via regional `PreparedKeyPool` / `StableKey`."
    (let ((segs-raw (%key-segments->cl segments)))
      (do
        (rt-raw <- (asks-rt runtime-handle))
        (from-ffi-rt runtime-error-from-status rt-raw "primary-key-encode"
          (fn () (lisp (-> (Result I32 Octets)) (rt-raw domain namespace segs-raw)
                   (rt:ffi-result (ffi:effect-primary-key-encode rt-raw domain namespace segs-raw)))))))))
