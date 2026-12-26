;;;; cl/effect/schema.lisp
;;;;
;;;; Bidirectional typed `Schema :a`, refinements, structured `SchemaIssue` paths,
;;;; `JsonDecode`, and `JsonEncode` strictly backed by Rust's regional `JsonWriter`
;;;; (`mandrill-ffi:effect-json-writer-*`, ZERO hand-concatenated JSON strings).

(in-package #:effect)

(coalton-toplevel

  ;; Structured Validation Paths & Errors -------------------------------------

  (derive Eq)
  (define-type SchemaPathSegment
    (PathField String)
    (PathIndex UFix)))

(def-record SchemaIssue (:eq cl:t)
  (:issue-path    (:list SchemaPathSegment) :accessor schema-issue-path)
  (:issue-message :string                   :accessor schema-issue-message))

(coalton-toplevel

  (define (%format-path-segments segs first?)
    (match segs
      ((Nil) "")
      ((Cons seg rest)
       (let ((piece (match seg
                      ((PathField name) (if first? name (cat "." name)))
                      ((PathIndex idx)  (cat "[" (ufix->string idx) "]")))))
         (cat piece (%format-path-segments rest False))))))

  (declare schema-issue-format (SchemaIssue -> String))
  (define (schema-issue-format iss)
    (let ((p (%format-path-segments (.issue-path iss) True)))
      (if (str-empty? p)
          (.issue-message iss)
          (cat p ": " (.issue-message iss)))))

  (derive Eq)
  (define-type SchemaError (SchemaError (List SchemaIssue)))
  (declare schema-error-issues (SchemaError -> (List SchemaIssue)))
  (define (schema-error-issues e) (match e ((SchemaError xs) xs)))

  (declare schema-error-first-message (SchemaError -> String))
  (define (schema-error-first-message e)
    "Return the raw message/error-code of the first `SchemaIssue` (without path prefix)."
    (match (schema-error-issues e)
      ((Nil) "schema error")
      ((Cons head _) (.issue-message head))))

  (declare schema-error-single ((List SchemaPathSegment) * String -> SchemaError))
  (define (schema-error-single path msg) (SchemaError (singleton (SchemaIssue path msg))))
  (declare schema-error-merge (SchemaError * SchemaError -> SchemaError))
  (define (schema-error-merge a b)       (SchemaError (append (schema-error-issues a) (schema-error-issues b))))

  (declare schema-ap ((Result SchemaError (:a -> :b)) * (Result SchemaError :a) -> (Result SchemaError :b)))
  (define (schema-ap rf ra)
    "Applicative validation combiner accumulating ALL `SchemaIssue`s via `schema-error-merge`."
    (match (Tuple rf ra)
      ((Tuple (Ok f)   (Ok a))   (Ok (f a)))
      ((Tuple (Err e1) (Err e2)) (Err (schema-error-merge e1 e2)))
      ((Tuple (Err e1) (Ok _))   (Err e1))
      ((Tuple (Ok _)   (Err e2)) (Err e2))))

  (define-instance (Semigroup SchemaError) (define (<> a b) (schema-error-merge a b)))
  (define-instance (Monoid SchemaError)    (define mempty (SchemaError Nil)))
  (define-instance (HasErrorMessage SchemaError)
    (define (error-message e)
      (match (schema-error-issues e)
        ((Nil) "schema error")
        ((Cons head _) (schema-issue-format head)))))

  (declare %prefix-error-path (SchemaPathSegment * SchemaError -> SchemaError))
  (define (%prefix-error-path seg err)
    (SchemaError (map (fn (iss) (SchemaIssue (Cons seg (.issue-path iss)) (.issue-message iss)))
                      (schema-error-issues err))))

  ;; Typed JSON AST (`JsonValue`) & Strict RFC 8259 Parser --------------------

  (derive Eq)
  (define-type JsonValue
    JsonNull
    (JsonBool Boolean)
    (JsonInt I64)
    (JsonFloat F64)
    (JsonString String)
    (JsonArray (List JsonValue))
    (JsonObject (List (Tuple String JsonValue))))

  (declare %raw-json-to-value (RawVal -> JsonValue))
  (define (%raw-json-to-value raw)
    (let ((tag (lisp (-> String) (raw) (cl:symbol-name (cl:car raw)))))
      (cond
        ((== tag "NULL")   JsonNull)
        ((== tag "BOOL")   (JsonBool (lisp (-> Boolean) (raw) (cl:not (cl:null (cl:cdr raw))))))
        ((== tag "INT")    (JsonInt (lisp (-> I64) (raw) (cl:cdr raw))))
        ((== tag "FLOAT")  (JsonFloat (lisp (-> F64) (raw) (cl:cdr raw))))
        ((== tag "STRING") (JsonString (lisp (-> String) (raw) (cl:cdr raw))))
        ((== tag "ARRAY")
         (JsonArray (map %raw-json-to-value (lisp (-> (List RawVal)) (raw) (cl:cdr raw)))))
        ((== tag "OBJECT")
         (JsonObject
          (map (fn (pair)
                 (Tuple (lisp (-> String) (pair) (cl:car pair))
                        (%raw-json-to-value (lisp (-> RawVal) (pair) (cl:cdr pair)))))
               (lisp (-> (List RawVal)) (raw) (cl:cdr raw)))))
        (True JsonNull))))

  (declare json-parse-value (UFix * String -> (Result SchemaError JsonValue)))
  (define (json-parse-value max-depth raw-json)
    "Strictly parse an RFC 8259 UTF-8 JSON string within explicit caller `max-depth`."
    (if (== max-depth 0)
        (Err (schema-error-single Nil "json-parse-value: max-depth must be >= 1"))
        (let ((parsed (lisp (-> RawVal) (raw-json max-depth)
                        (rt:parse-json-to-ast raw-json max-depth))))
          (if (lisp (-> Boolean) (parsed) (cl:eq (cl:car parsed) :ok))
              (Ok (%raw-json-to-value (lisp (-> RawVal) (parsed) (cl:cdr parsed))))
              (Err (schema-error-single Nil (lisp (-> String) (parsed) (cl:cdr parsed)))))))))

;; Rust Regional `JsonWriter` (ACL2 Domain 17 Validated, ZERO Hand-Concatenated JSON)

(def-record JsonWriter (:accessors cl:nil)
  (:jw-rt RuntimeHandle)
  (:jw-id :u64))

(cl:macrolet
    ((def-jw-ops (cl:&rest specs)
       `(cl:progn
          ,@(cl:mapcar
             (cl:lambda (spec)
               (cl:destructuring-bind (fn-name params ffi-fn acl2-ops) spec
                 (cl:let* ((w-sym 'w)
                           (ctx-str (cl:string-downcase (cl:symbol-name fn-name)))
                           (pnames (cl:mapcar #'cl:first params)))
                   `(def-ffi-effect ,fn-name ((,w-sym JsonWriter) ,@params -> :unit)
                      :from-handle (,w-sym .jw-rt)
                      :err RuntimeError :err-fn runtime-error-from-status
                      :ctx ,ctx-str :status cl:t
                      :let-binds ((wid (.jw-id ,w-sym)))
                      :lisp (cl:let ((tr-st (rt:step-json-writer-by-id wid ,@acl2-ops)))
                              (cl:if (cl:zerop tr-st)
                                     (,ffi-fn rt-raw wid ,@pnames)
                                     tr-st))))))
             specs))))
  (def-jw-ops
    (json-writer-begin-object       ()                           rt:ffi-json-writer-begin-object       (:begin-obj))
    (json-writer-end-object         ()                           rt:ffi-json-writer-end-object         (:end-obj))
    (json-writer-begin-array        ()                           rt:ffi-json-writer-begin-array        (:begin-arr))
    (json-writer-end-array          ()                           rt:ffi-json-writer-end-array          (:end-arr))
    (json-writer-key                ((key :string))              rt:ffi-json-writer-key                (:key))
    (json-writer-field-str          ((key :string) (val :string)) rt:ffi-json-writer-field-str         (:key :scalar))
    (json-writer-field-i64          ((key :string) (val :i64))   rt:ffi-json-writer-field-i64          (:key :scalar))
    (json-writer-field-u64          ((key :string) (val :u64))   rt:ffi-json-writer-field-u64          (:key :scalar))
    (json-writer-field-f64          ((key :string) (val :f64))   rt:ffi-json-writer-field-f64          (:key :scalar))
    (json-writer-field-bool         ((key :string) (val :bool))  rt:ffi-json-writer-field-bool         (:key :scalar))
    (json-writer-field-null         ((key :string))              rt:ffi-json-writer-field-null         (:key :scalar))
    (json-writer-value-str          ((val :string))              rt:ffi-json-writer-value-str          (:scalar))
    (json-writer-value-i64          ((val :i64))                 rt:ffi-json-writer-value-i64          (:scalar))
    (json-writer-value-u64          ((val :u64))                 rt:ffi-json-writer-value-u64          (:scalar))
    (json-writer-value-number-token ((tok :string))              rt:ffi-json-writer-value-number-token (:scalar))
    (json-writer-value-f64          ((val :f64))                 rt:ffi-json-writer-value-f64          (:scalar))
    (json-writer-value-bool         ((val :bool))                rt:ffi-json-writer-value-bool         (:scalar))
    (json-writer-value-null         ()                           rt:ffi-json-writer-value-null         (:scalar))))

(coalton-toplevel

  (declare %validate-jw-bounds (UFix * UFix -> (Effect :r RuntimeError Unit)))
  (define (%validate-jw-bounds max-bytes max-depth)
    "Validate `(max-bytes, max-depth)` fail-closed via ACL2 Domain 17 `initial-json-writer-state`."
    (eff-from-result
     (match (lisp (-> (Result String Unit)) (max-bytes max-depth)
              (cl:let ((init (mandrill-formal-kernels:initial-json-writer-state max-bytes max-depth)))
                (cl:if (cl:eq (cl:first init) :ok)
                       (rt:make-result-ok rt:*coalton-unit*)
                       (rt:make-result-err
                        (cl:format cl:nil "JsonWriter rejected by ACL2 initial-json-writer-state: ~S"
                                   (cl:second init))))))
       ((Ok _)    (Ok Unit))
       ((Err msg) (Err (RtInvalidConfig msg))))))

  (declare json-with-writer-on (RuntimeHandle * UFix * (JsonWriter -> (Effect :r RuntimeError Unit)) -> (Effect :r RuntimeError String)))
  (define (json-with-writer-on rt-h max-bytes write-fn)
    "Allocate a Rust regional `JsonWriter` directly on `rt-h` (`max-bytes == 0` derives exact per-slot cap from verified `R`), run `write-fn`, and finalize into UTF-8 JSON (0-leak release on error/interruption)."
    (let ((rt-raw (runtime-handle-raw rt-h))
          (acl2-bytes (if (== max-bytes 0) 1 max-bytes)))
      (do
        (%validate-jw-bounds acl2-bytes 64)
        (wid <- (from-ffi-rt runtime-error-from-status rt-raw "json-writer-begin"
                  (fn () (lisp (-> (Result I32 U64)) (rt-raw max-bytes)
                           (rt:ffi-result (rt:ffi-json-writer-begin rt-raw max-bytes))))))
        (eff-ensuring
         (do
           (write-fn (JsonWriter rt-h wid))
           (from-ffi-rt runtime-error-from-status rt-raw "json-writer-finish"
             (fn () (lisp (-> (Result I32 String)) (rt-raw wid max-bytes)
                      (rt:ffi-result (rt:ffi-json-writer-finish rt-raw wid max-bytes))))))
         (eff-sync (fn () (lisp (-> Unit) (rt-raw wid)
                            (cl:progn (rt:ffi-json-writer-release rt-raw wid) rt:*coalton-unit*))))))))

  (declare json-with-writer (HasRuntime :r => UFix * (JsonWriter -> (Effect :r RuntimeError Unit)) -> (Effect :r RuntimeError String)))
  (define (json-with-writer max-bytes write-fn)
    "Allocate a Rust regional `JsonWriter` (`max-bytes == 0` derives exact per-slot cap from verified `R`), run `write-fn`, and finalize into UTF-8 JSON (0-leak release on error/interruption)."
    (do
      (rt-h <- (eff-asks runtime-handle))
      (json-with-writer-on rt-h max-bytes write-fn)))

  (declare json-with-writer-with-depth-on (RuntimeHandle * UFix * UFix * (JsonWriter -> (Effect :r RuntimeError Unit)) -> (Effect :r RuntimeError String)))
  (define (json-with-writer-with-depth-on rt-h max-bytes max-depth write-fn)
    "Allocate a regional `PreparedJsonWriterPool`-backed `JsonWriter` with explicit `max-bytes >= 1` and `max-depth >= 1` validated fail-closed via ACL2 Domain 17."
    (let ((rt-raw (runtime-handle-raw rt-h)))
      (do
        (%validate-jw-bounds max-bytes max-depth)
        (wid <- (from-ffi-rt runtime-error-from-status rt-raw "json-writer-begin-with-depth"
                  (fn () (lisp (-> (Result I32 U64)) (rt-raw max-bytes max-depth)
                           (rt:ffi-result (rt:ffi-json-writer-begin-with-depth rt-raw max-bytes max-depth))))))
        (eff-ensuring
         (do
           (write-fn (JsonWriter rt-h wid))
           (from-ffi-rt runtime-error-from-status rt-raw "json-writer-finish"
             (fn () (lisp (-> (Result I32 String)) (rt-raw wid max-bytes)
                      (rt:ffi-result (rt:ffi-json-writer-finish rt-raw wid max-bytes))))))
         (eff-sync (fn () (lisp (-> Unit) (rt-raw wid)
                            (cl:progn (rt:ffi-json-writer-release rt-raw wid) rt:*coalton-unit*))))))))

  (declare json-with-writer-with-depth (HasRuntime :r => UFix * UFix * (JsonWriter -> (Effect :r RuntimeError Unit)) -> (Effect :r RuntimeError String)))
  (define (json-with-writer-with-depth max-bytes max-depth write-fn)
    "Allocate a regional `PreparedJsonWriterPool`-backed `JsonWriter` with explicit `max-bytes` and `max-depth`."
    (do
      (rt-h <- (eff-asks runtime-handle))
      (json-with-writer-with-depth-on rt-h max-bytes max-depth write-fn)))

  ;; `JsonFieldEncode`, `JsonEncode`, & `JsonDecode` Typeclasses --------------

  (define-class (JsonFieldEncode :a)
    (json-write-field (JsonWriter * String * :a -> (Effect :r RuntimeError Unit))))

  (define-instance (JsonFieldEncode String)
    (define (json-write-field w k v) (json-writer-field-str w k v)))

  (define-instance (JsonFieldEncode I64)
    (define (json-write-field w k v) (json-writer-field-i64 w k v)))

  (define-instance (JsonFieldEncode U16)
    (define (json-write-field w k v)
      (json-writer-field-i64 w k (lisp (-> I64) (v) v))))

  (define-instance (JsonFieldEncode U32)
    (define (json-write-field w k v)
      (json-writer-field-i64 w k (lisp (-> I64) (v) v))))

  (define-instance (JsonFieldEncode UFix)
    (define (json-write-field w k v)
      (json-writer-field-i64 w k (lisp (-> I64) (v) v))))

  (define-instance (JsonFieldEncode U64)
    (define (json-write-field w k v)
      (json-writer-field-u64 w k v)))

  (define-instance (JsonFieldEncode Boolean)
    (define (json-write-field w k v) (json-writer-field-bool w k v)))

  (define-instance (JsonFieldEncode F64)
    (define (json-write-field w k v) (json-writer-field-f64 w k v)))

  (define-instance (JsonFieldEncode :a => JsonFieldEncode (Optional :a))
    (define (json-write-field w k opt)
      (match opt
        ((None)   (eff-unit))
        ((Some v) (json-write-field w k v)))))

  (define-class (JsonEncode :a)
    (json-write-into (JsonWriter * :a -> (Effect :r RuntimeError Unit))))

  (define-class (JsonDecode :a)
    (json-decode-value (JsonValue -> (Result SchemaError :a))))

  (declare %json-with-writer-derived (RuntimeHandle * (JsonWriter -> (Effect :r RuntimeError Unit)) -> (Effect :r RuntimeError String)))
  (define (%json-with-writer-derived rt-h write-fn)
    "Allocate a Rust regional `JsonWriter` deriving exact per-slot capacity from verified `R`, run `write-fn`, and finalize."
    (json-with-writer-on rt-h 0 write-fn))

  (declare json-encode-string ((HasRuntime :r) (JsonEncode :a) => UFix * :a -> (Effect :r RuntimeError String)))
  (define (json-encode-string max-bytes val)
    (json-with-writer max-bytes (fn (w) (json-write-into w val))))

  (declare json-encode ((HasRuntime :r) (JsonEncode :a) => :a -> (Effect :r RuntimeError String)))
  (define (json-encode val)
    "Serialize `val` via Rust's regional `JsonWriter`, deriving the exact per-slot cap from verified `R`."
    (do
      (rt-h <- (eff-asks runtime-handle))
      (%json-with-writer-derived rt-h (fn (w) (json-write-into w val)))))

  (declare json-decode-string (JsonDecode :a => UFix * String -> (Result SchemaError :a)))
  (define (json-decode-string max-depth raw-json)
    (do
      (jv <- (json-parse-value max-depth raw-json))
      (json-decode-value jv)))

  (define-instance (JsonEncode String)
    (define (json-write-into w s) (json-writer-value-str w s)))

  (define-instance (JsonEncode I64)
    (define (json-write-into w n) (json-writer-value-i64 w n)))

  (define-instance (JsonEncode U64)
    (define (json-write-into w n) (json-writer-value-u64 w n)))

  (define-instance (JsonEncode F64)
    (define (json-write-into w f) (json-writer-value-f64 w f)))

  (define-instance (JsonEncode Boolean)
    (define (json-write-into w b) (json-writer-value-bool w b)))

  (define-instance (JsonEncode :a => JsonEncode (List :a))
    (define (json-write-into w xs)
      (do
        (json-writer-begin-array w)
        (eff-for-each xs (fn (item) (json-write-into w item)))
        (json-writer-end-array w))))

  (define-instance (JsonEncode JsonValue)
    (define (json-write-into w jv)
      (match jv
        ((JsonNull)     (json-writer-value-null w))
        ((JsonBool b)   (json-writer-value-bool w b))
        ((JsonInt n)    (json-writer-value-i64 w n))
        ((JsonFloat f)  (json-writer-value-f64 w f))
        ((JsonString s) (json-writer-value-str w s))
        ((JsonArray items)
         (do
           (json-writer-begin-array w)
           (eff-for-each items (fn (item) (json-write-into w item)))
           (json-writer-end-array w)))
        ((JsonObject fields)
         (do
           (json-writer-begin-object w)
           (eff-for-each fields
             (fn (entry)
               (match entry
                 ((Tuple k v) (do (json-writer-key w k) (json-write-into w v))))))
           (json-writer-end-object w))))))

  (define-instance (JsonFieldEncode JsonValue)
    (define (json-write-field w k v)
      (do (json-writer-key w k) (json-write-into w v))))

  (define-instance (JsonEncode :a => JsonFieldEncode (List :a))
    (define (json-write-field w k xs)
      (do (json-writer-key w k) (json-write-into w xs))))

  (define-instance (JsonDecode String)
    (define (json-decode-value jv)
      (match jv
        ((JsonString s) (Ok s))
        (_ (Err (schema-error-single Nil "expected JSON string"))))))

  (define-instance (JsonDecode I64)
    (define (json-decode-value jv)
      (match jv
        ((JsonInt n) (Ok n))
        (_ (Err (schema-error-single Nil "expected JSON 64-bit integer"))))))

  (define-instance (JsonDecode Boolean)
    (define (json-decode-value jv)
      (match jv
        ((JsonBool b) (Ok b))
        (_ (Err (schema-error-single Nil "expected JSON boolean"))))))

  (define-instance (JsonDecode F64)
    (define (json-decode-value jv)
      (match jv
        ((JsonFloat f) (Ok f))
        ((JsonInt n)   (Ok (lisp (-> F64) (n) (cl:float n 1.0d0))))
        (_ (Err (schema-error-single Nil "expected JSON number (F64)"))))))

  (define-instance (JsonDecode U64)
    (define (json-decode-value jv)
      (match jv
        ((JsonInt n)
         (if (>= n 0)
             (Ok (lisp (-> U64) (n) n))
             (Err (schema-error-single Nil "expected non-negative JSON integer (U64)"))))
        (_ (Err (schema-error-single Nil "expected JSON unsigned 64-bit integer"))))))

  (define (%json-decode-list-items items idx acc errs)
    (match items
      ((Nil)
       (match errs
         ((Nil) (Ok (reverse acc)))
         (_     (Err (SchemaError errs)))))
      ((Cons item rest)
       (match (json-decode-value item)
         ((Ok v)  (%json-decode-list-items rest (+ idx 1) (Cons v acc) errs))
         ((Err e) (%json-decode-list-items rest (+ idx 1) acc
                                           (append errs (schema-error-issues
                                                         (%prefix-error-path (PathIndex idx) e)))))))))

  (define-instance (JsonDecode :a => JsonDecode (List :a))
    (define (json-decode-value jv)
      (match jv
        ((JsonArray items) (%json-decode-list-items items 0 Nil Nil))
        (_ (Err (schema-error-single Nil "expected JSON array"))))))

  (define-instance (JsonDecode :a => JsonDecode (Optional :a))
    (define (json-decode-value jv)
      (match jv
        ((JsonNull) (Ok None))
        (other      (map Some (json-decode-value other)))))))

;; Bidirectional Typed `Schema :a` & Refinements ------------------------------

(def-record (Schema :a) (:accessors cl:nil)
  (:sch-decode (JsonValue -> (Result SchemaError :a)))
  (:sch-encode (:a -> JsonValue)))

(coalton-toplevel

  (declare schema-decode ((Schema :a) * JsonValue -> (Result SchemaError :a)))
  (define (schema-decode sch jv)  ((.sch-decode sch) jv))
  (declare schema-encode ((Schema :a) * :a -> JsonValue))
  (define (schema-encode sch val) ((.sch-encode sch) val))

  (declare schema-string (Void -> (Schema String)))
  (define (schema-string)
    (Schema (fn (jv) (match jv ((JsonString s) (Ok s)) (_ (Err (schema-error-single Nil "expected string")))))
            JsonString))

  (declare schema-uuid (Void -> (Schema String)))
  (define (schema-uuid)
    (schema-refine valid-uuid? "expected valid RFC-4122 UUID" (schema-string)))

  (declare schema-slug (Void -> (Schema String)))
  (define (schema-slug)
    (schema-refine valid-slug? "expected lowercase ASCII slug (a-z, 0-9, -, _)" (schema-string)))

  (declare schema-i64 (Void -> (Schema I64)))
  (define (schema-i64)
    (Schema (fn (jv)
              (match jv
                ((JsonInt n)    (Ok n))
                ((JsonString s) (match (parse-i64 s)
                                  ((Some n) (Ok n))
                                  ((None)   (Err (schema-error-single Nil "expected 64-bit integer")))))
                (_              (Err (schema-error-single Nil "expected 64-bit integer")))))
            JsonInt))

  (declare schema-u64 (Void -> (Schema U64)))
  (define (schema-u64)
    (Schema (fn (jv)
              (match jv
                ((JsonInt n)
                 (if (>= n 0)
                     (Ok (lisp (-> U64) (n) n))
                     (Err (schema-error-single Nil "expected unsigned 64-bit integer"))))
                ((JsonString s)
                 (match (parse-u64 s)
                   ((Some n) (Ok n))
                   ((None)   (Err (schema-error-single Nil "expected unsigned 64-bit integer")))))
                (_ (Err (schema-error-single Nil "expected unsigned 64-bit integer")))))
            (fn (u)
              (if (lisp (-> Boolean) (u) (cl:<= u #x7fffffffffffffff))
                  (JsonInt (lisp (-> I64) (u) u))
                  (JsonString (u64->string u))))))

  (declare schema-f64 (Void -> (Schema F64)))
  (define (schema-f64)
    (Schema (fn (jv)
              (match jv
                ((JsonFloat f)  (Ok f))
                ((JsonInt n)    (Ok (lisp (-> F64) (n) (cl:float n 1.0d0))))
                ((JsonString s) (match (parse-f64 s)
                                  ((Some f) (Ok f))
                                  ((None)   (Err (schema-error-single Nil "expected floating-point number")))))
                (_              (Err (schema-error-single Nil "expected floating-point number")))))
            JsonFloat))

  (declare schema-bool (Void -> (Schema Boolean)))
  (define (schema-bool)
    (Schema (fn (jv)
              (match jv
                ((JsonBool b) (Ok b))
                ((JsonString s)
                 (let ((lc (str:downcase (str-trim s))))
                   (cond
                     ((or (== lc "true")  (== lc "1") (== lc "yes") (== lc "on"))  (Ok True))
                     ((or (== lc "false") (== lc "0") (== lc "no")  (== lc "off")) (Ok False))
                     (True (Err (schema-error-single Nil "expected boolean"))))))
                (_ (Err (schema-error-single Nil "expected boolean")))))
            JsonBool))

  (declare schema-with-error (String * (Schema :a) -> (Schema :a)))
  (define (schema-with-error msg base)
    "Replace any decoding error message from `base` with custom message/code `msg`."
    (Schema
     (fn (jv)
       (match (schema-decode base jv)
         ((Ok v)  (Ok v))
         ((Err _) (Err (schema-error-single Nil msg)))))
     (.sch-encode base)))

  (declare schema-refine ((:a -> Boolean) * String * (Schema :a) -> (Schema :a)))
  (define (schema-refine pred msg base)
    (Schema
     (fn (jv)
       (do
         (a <- (schema-decode base jv))
         (if (pred a) (Ok a) (Err (schema-error-single Nil msg)))))
     (.sch-encode base)))

  (declare schema-transform ((:a -> (Result String :b)) * (:b -> :a) * (Schema :a) -> (Schema :b)))
  (define (schema-transform decode-step encode-step base)
    (Schema
     (fn (jv)
       (do
         (a <- (schema-decode base jv))
         (match (decode-step a)
           ((Ok b)    (Ok b))
           ((Err msg) (Err (schema-error-single Nil msg))))))
     (fn (b) (schema-encode base (encode-step b)))))

  (declare schema-trimmed ((Schema String) -> (Schema String)))
  (define (schema-trimmed base)
    "Trim leading and trailing ASCII whitespace before downstream validation."
    (schema-transform (fn (s) (Ok (str-trim s))) id base))

  (declare schema-downcased ((Schema String) -> (Schema String)))
  (define (schema-downcased base)
    "Downcase decoded string before downstream validation."
    (schema-transform (fn (s) (Ok (str:downcase s))) id base))

  (declare schema-non-empty-string (Void -> (Schema String)))
  (define (schema-non-empty-string)
    (schema-refine non-empty? "string must not be empty" (schema-string)))

  (declare schema-min-length (UFix * (Schema String) -> (Schema String)))
  (define (schema-min-length min-len base)
    (schema-refine (fn (s) (>= (str:length s) min-len))
                   (cat "string length must be >= " (ufix->string min-len))
                   base))

  (declare schema-max-length (UFix * (Schema String) -> (Schema String)))
  (define (schema-max-length max-len base)
    (schema-refine (fn (s) (<= (str:length s) max-len))
                   (cat "string length must be <= " (ufix->string max-len))
                   base))

  (declare schema-int-range (I64 * I64 -> (Schema I64)))
  (define (schema-int-range lo hi)
    (schema-refine (fn (n) (and (>= n lo) (<= n hi)))
                   (cat "integer must be within [" (i64->string lo) ", " (i64->string hi) "]")
                   (schema-i64)))

  (declare schema-u64-range (U64 * U64 -> (Schema U64)))
  (define (schema-u64-range lo hi)
    (schema-refine (fn (n) (and (>= n lo) (<= n hi)))
                   (cat "unsigned integer must be within [" (u64->string lo) ", " (u64->string hi) "]")
                   (schema-u64)))

  (declare schema-f64-range (F64 * F64 -> (Schema F64)))
  (define (schema-f64-range lo hi)
    (schema-refine (fn (n) (and (>= n lo) (<= n hi)))
                   (cat "number must be within [" (f64->string lo) ", " (f64->string hi) "]")
                   (schema-f64)))

  (define (%decode-list-items item-sch items idx acc errs)
    (match items
      ((Nil)
       (match errs
         ((Nil) (Ok (reverse acc)))
         (_     (Err (SchemaError errs)))))
      ((Cons item rest)
       (match (schema-decode item-sch item)
         ((Ok v)  (%decode-list-items item-sch rest (+ idx 1) (Cons v acc) errs))
         ((Err e) (%decode-list-items item-sch rest (+ idx 1) acc
                                      (append errs (schema-error-issues
                                                    (%prefix-error-path (PathIndex idx) e)))))))))

  (declare schema-list ((Schema :a) -> (Schema (List :a))))
  (define (schema-list item-sch)
    (Schema
     (fn (jv)
       (match jv
         ((JsonArray items) (%decode-list-items item-sch items 0 Nil Nil))
         (_ (Err (schema-error-single Nil "expected JSON array")))))
     (fn (xs) (JsonArray (map (fn (x) (schema-encode item-sch x)) xs)))))

  (declare schema-optional ((Schema :a) -> (Schema (Optional :a))))
  (define (schema-optional inner)
    (Schema
     (fn (jv)
       (match jv
         ((JsonNull) (Ok None))
         (other      (map Some (schema-decode inner other)))))
     (fn (opt)
       (match opt
         ((None)   JsonNull)
         ((Some v) (schema-encode inner v))))))

  (define (%lookup-json-field key pairs)
    (match pairs
      ((Nil) None)
      ((Cons (Tuple k v) rest) (if (== k key) (Some v) (%lookup-json-field key rest)))))

  (define (%require-json-object obj)
    (match obj
      ((JsonObject pairs) (Ok pairs))
      (_ (Err (schema-error-single Nil "expected JSON object")))))

  (define (%decode-field-with-path field-name field-sch raw-val)
    (match (schema-decode field-sch raw-val)
      ((Ok v)  (Ok v))
      ((Err e) (Err (%prefix-error-path (PathField field-name) e)))))

  (declare %override-field-error (String * (Optional String) * (Result SchemaError :a) -> (Result SchemaError :a)))
  (define (%override-field-error field-name custom-err res)
    (match (Tuple custom-err res)
      ((Tuple (Some msg) (Err _))
       (Err (schema-error-single (singleton (PathField field-name)) msg)))
      (_ res)))

  (declare json-object-field (String * (Schema :a) * JsonValue -> (Result SchemaError :a)))
  (define (json-object-field field-name field-sch obj)
    "Decode required object field `field-name`, prefixing nested issues with `(PathField field-name)`."
    (do
      (pairs <- (%require-json-object obj))
      (match (%lookup-json-field field-name pairs)
        ((None)         (Err (schema-error-single (singleton (PathField field-name)) "missing required field")))
        ((Some raw-val) (%decode-field-with-path field-name field-sch raw-val)))))

  (declare json-object-field-with-error (String * (Schema :a) * (Optional String) * JsonValue -> (Result SchemaError :a)))
  (define (json-object-field-with-error field-name field-sch custom-err obj)
    "Decode required object field `field-name`, applying optional custom error message/code on failure."
    (%override-field-error field-name custom-err (json-object-field field-name field-sch obj)))

  (declare json-object-optional-field (String * (Schema :a) * JsonValue -> (Result SchemaError (Optional :a))))
  (define (json-object-optional-field field-name field-sch obj)
    "Decode optional object field `field-name` (absent or `null` -> `Ok None`)."
    (do
      (pairs <- (%require-json-object obj))
      (match (%lookup-json-field field-name pairs)
        ((None)            (Ok None))
        ((Some (JsonNull)) (Ok None))
        ((Some raw-val)    (map Some (%decode-field-with-path field-name field-sch raw-val))))))

  (declare json-object-optional-field-with-error (String * (Schema :a) * (Optional String) * JsonValue -> (Result SchemaError (Optional :a))))
  (define (json-object-optional-field-with-error field-name field-sch custom-err obj)
    "Decode optional object field `field-name`, applying optional custom error message/code on invalid value."
    (%override-field-error field-name custom-err (json-object-optional-field field-name field-sch obj)))

  (declare json-object-default-field (String * (Schema :a) * :a * Boolean * (Optional String) * JsonValue -> (Result SchemaError :a)))
  (define (json-object-default-field field-name field-sch default-val blank-as-empty? custom-err obj)
    "Decode field `field-name`, substituting `default-val` when absent, `JsonNull`, or empty string (or whitespace-only when `blank-as-empty?` is True)."
    (%override-field-error
     field-name
     custom-err
     (do
       (pairs <- (%require-json-object obj))
       (match (%lookup-json-field field-name pairs)
         ((None)            (Ok default-val))
         ((Some (JsonNull)) (Ok default-val))
         ((Some (JsonString s))
          (if (or (str-empty? s) (and blank-as-empty? (str-blank? s)))
              (Ok default-val)
              (%decode-field-with-path field-name field-sch (JsonString s))))
         ((Some raw-val)
          (%decode-field-with-path field-name field-sch raw-val))))))

  ;; ONE Immutable Context-Independent `Params` + Unified Malli Decode --------

  (derive Eq)
  (define-type Params (%Params (List (Tuple String JsonValue))))

  (declare params-empty (Void -> Params))
  (define (params-empty) (%Params Nil))

  (declare params-entries (Params -> (List (Tuple String JsonValue))))
  (define (params-entries p) (match p ((%Params xs) xs)))

  (declare params-to-json (Params -> JsonValue))
  (define (params-to-json p) (JsonObject (params-entries p)))

  (declare %json-value->opt-string (JsonValue -> (Optional String)))
  (define (%json-value->opt-string jv)
    (match jv
      ((JsonString s) (Some s))
      ((JsonInt n)    (Some (i64->string n)))
      ((JsonFloat f)  (Some (f64->string f)))
      ((JsonBool b)   (Some (if b "true" "false")))
      (_              None)))

  (declare %upsert-json-pair (String * JsonValue * (List (Tuple String JsonValue)) -> (List (Tuple String JsonValue))))
  (define (%upsert-json-pair key val entries)
    (match entries
      ((Nil) (singleton (Tuple key val)))
      ((Cons (Tuple k v) rest)
       (if (== k key)
           (Cons (Tuple key val) rest)
           (Cons (Tuple k v) (%upsert-json-pair key val rest))))))

  (declare %merge-json-pairs ((List (Tuple String JsonValue)) * (List (Tuple String JsonValue)) -> (List (Tuple String JsonValue))))
  (define (%merge-json-pairs acc overrides)
    (match overrides
      ((Nil) acc)
      ((Cons (Tuple k v) rest) (%merge-json-pairs (%upsert-json-pair k v acc) rest))))

  (declare params-from-pairs ((List (Tuple String String)) -> Params))
  (define (params-from-pairs pairs)
    "Build immutable `Params` from `(List (Tuple String String))` (forms, query strings, matchdicts, env, globals)."
    (%Params (map (fn (pair) (match pair ((Tuple k v) (Tuple k (JsonString v))))) pairs)))

  (declare params-from-json (JsonValue -> (Result SchemaError Params)))
  (define (params-from-json jv)
    "Build immutable `Params` from a `JsonObject`, preserving typed JSON values losslessly."
    (match jv
      ((JsonObject pairs) (Ok (%Params pairs)))
      (_ (Err (schema-error-single Nil "expected JSON object")))))

  (declare %raw-alist-val->json (RawVal -> JsonValue))
  (define (%raw-alist-val->json raw)
    (cond
      ((lisp (-> Boolean) (raw) (cl:null raw))          JsonNull)
      ((lisp (-> Boolean) (raw) (cl:stringp raw))       (JsonString (lisp (-> String) (raw) raw)))
      ((lisp (-> Boolean) (raw) (cl:eq raw cl:t))       (JsonBool True))
      ((lisp (-> Boolean) (raw) (cl:integerp raw))      (JsonInt (lisp (-> I64) (raw) raw)))
      ((lisp (-> Boolean) (raw) (cl:floatp raw))        (JsonFloat (lisp (-> F64) (raw) (cl:float raw 1.0d0))))
      (True                                             (JsonString (lisp (-> String) (raw) (cl:princ-to-string raw))))))

  (declare %raw-alist->json-pairs (RawVal -> (List (Tuple String JsonValue))))
  (define (%raw-alist->json-pairs alist)
    (if (lisp (-> Boolean) (alist) (cl:null alist))
        Nil
        (let ((k (lisp (-> String) (alist)
                   (cl:let ((raw-k (cl:caar alist)))
                     (cl:if (cl:stringp raw-k)
                            raw-k
                            (cl:string-downcase (cl:princ-to-string raw-k))))))
              (v (%raw-alist-val->json (lisp (-> RawVal) (alist) (cl:cdar alist))))
              (rest (lisp (-> RawVal) (alist) (cl:cdr alist))))
          (Cons (Tuple k v) (%raw-alist->json-pairs rest)))))

  (declare params-from-alist (RawVal -> Params))
  (define (params-from-alist alist)
    "Build immutable `Params` from a Common Lisp alist `((k . v) ...)`."
    (%Params (%raw-alist->json-pairs alist)))

  (define (%params-to-pairs-acc xs acc)
    (match xs
      ((Nil) (reverse acc))
      ((Cons (Tuple k v) rest)
       (match (%json-value->opt-string v)
         ((Some s) (%params-to-pairs-acc rest (Cons (Tuple k s) acc)))
         ((None)   (%params-to-pairs-acc rest acc))))))

  (declare params-to-pairs (Params -> (List (Tuple String String))))
  (define (params-to-pairs p)
    "Project scalar entries of `Params` into `(List (Tuple String String))`."
    (%params-to-pairs-acc (params-entries p) Nil))

  (declare params-get (String * Params -> (Optional String)))
  (define (params-get key p)
    "Look up `key` in immutable `Params`, returning `(Some string)` or `None`."
    (match (%lookup-json-field key (params-entries p))
      ((None)    None)
      ((Some jv) (%json-value->opt-string jv))))

  (declare params-get-or (String * String * Params -> String))
  (define (params-get-or key fallback p)
    "Look up `key` in immutable `Params`, returning `fallback` when absent or null."
    (opt-or fallback (params-get key p)))

  (declare params-set (String * String * Params -> Params))
  (define (params-set key val p)
    "Immutably set `key` to string `val` in `Params` (returning a new `Params`)."
    (%Params (%upsert-json-pair key (JsonString val) (params-entries p))))

  (declare params-merge (Params * Params -> Params))
  (define (params-merge base overrides)
    "Immutably merge two `Params` values; keys in `overrides` take precedence over `base`."
    (%Params (%merge-json-pairs (params-entries base) (params-entries overrides))))

  (declare params-decode ((Schema :a) * Params -> (Result SchemaError :a)))
  (define (params-decode sch p)
    "Decode immutable `Params` (from JSON, form, query, matchdict, globals, or env) through ONE Malli `Schema`."
    (schema-decode sch (params-to-json p)))

  (define-instance (JsonEncode Params)
    (define (json-write-into w p)
      (json-write-into w (params-to-json p)))))
