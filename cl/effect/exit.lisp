;;;; cl/effect/exit.lisp
;;;;
;;;; 5-channel `Exit :e :a` mirroring `crates/effect::Exit<A, E>`, plus opaque
;;;; `RawVal` and immutable/owned byte buffer `Octets`.

(in-package #:effect)

(coalton-toplevel

  ;; ---------------------------------------------------------------------------
  ;; Low-level opaque CL value & byte buffer types
  ;; ---------------------------------------------------------------------------

  (repr :native cl:t)
  (define-type RawVal
    "Opaque native Common Lisp value used inside trampoline AST nodes and opaque handles.")

  (repr :native (cl:simple-array (cl:unsigned-byte 8) (cl:*)))
  (define-type Octets
    "Owned byte buffer backed by a specialized `(simple-array (unsigned-byte 8) (*))`.")

  (declare octets-empty (Void -> Octets))
  (define (octets-empty)
    "Return an empty 0-byte `Octets` buffer."
    (lisp (-> Octets) ()
      (rt:make-empty-octets)))

  (declare octets-length (Octets -> UFix))
  (define (octets-length bs)
    "Return byte length of `bs`."
    (lisp (-> UFix) (bs)
      (rt:octets-length bs)))

  (declare octets-from-string (String -> Octets))
  (define (octets-from-string s)
    "Encode UTF-8 string `s` into `Octets`."
    (lisp (-> Octets) (s)
      (rt:string->octets s)))

  (declare octets->string (Octets -> (Result String String)))
  (define (octets->string bs)
    "Strictly decode UTF-8 `bs` into a `String`, returning `Err` on invalid UTF-8."
    (let ((pair (lisp (-> RawVal) (bs)
                  (rt:octets->string-checked bs))))
      (if (lisp (-> Boolean) (pair) (cl:car pair))
          (Ok (lisp (-> String) (pair) (cl:cdr pair)))
          (Err (lisp (-> String) (pair) (cl:cdr pair))))))

  (declare octets->non-empty-string-or (Octets * String -> String))
  (define (octets->non-empty-string-or bs fallback)
    "Decode UTF-8 `bs`, returning `fallback` on invalid UTF-8 or empty string."
    (match (octets->string bs)
      ((Ok s)  (if (non-empty? s) s fallback))
      ((Err _) fallback)))

  (declare octets-from-list ((List U8) -> Octets))
  (define (octets-from-list xs)
    "Construct `Octets` from a list of `U8` bytes."
    (lisp (-> Octets) (xs)
      (rt:list->octets xs)))

  (declare octets->list (Octets -> (List U8)))
  (define (octets->list bs)
    "Convert `Octets` to a list of `U8` bytes."
    (lisp (-> (List U8)) (bs)
      (rt:octets->list bs)))

  (declare octets-equal? (Octets * Octets -> Boolean))
  (define (octets-equal? a b)
    "Bytewise equality of two `Octets` buffers."
    (lisp (-> Boolean) (a b)
      (rt:octets-equal-p a b)))

  (define-instance (Eq Octets)
    (define (== a b)
      (octets-equal? a b)))

  (declare octets->hex (Octets -> String))
  (define (octets->hex bs)
    "Lowercase hexadecimal encoding of `bs`."
    (lisp (-> String) (bs)
      (rt:octets->hex bs)))

  ;; ---------------------------------------------------------------------------
  ;; Shared Pure String, Integer, Optional, & List Utilities (Zero Duplication)
  ;; ---------------------------------------------------------------------------

  (declare str-empty? (String -> Boolean))
  (define (str-empty? s)
    (== (str:length s) 0))

  (declare str-blank? (String -> Boolean))
  (define (str-blank? s)
    "True when `s` is empty or contains only ASCII whitespace."
    (lisp (-> Boolean) (s)
      (cl:zerop (cl:length (cl:string-trim '(#\Space #\Tab #\Return #\Newline) s)))))

  (declare non-empty? (String -> Boolean))
  (define (non-empty? s)
    (> (str:length s) 0))

  (declare str-trim (String -> String))
  (define (str-trim s)
    "Strip leading and trailing ASCII whitespace (`Space`, `Tab`, `Return`, `Newline`)."
    (lisp (-> String) (s)
      (cl:string-trim '(#\Space #\Tab #\Return #\Newline) s)))

  (declare str-contains? (String * String -> Boolean))
  (define (str-contains? haystack needle)
    (lisp (-> Boolean) (haystack needle)
      (cl:not (cl:null (cl:search needle haystack)))))

  (declare str-starts-with? (String * String -> Boolean))
  (define (str-starts-with? text prefix)
    (lisp (-> Boolean) (text prefix)
      (cl:let ((plen (cl:length prefix)))
        (cl:and (cl:<= plen (cl:length text))
                (cl:string= text prefix :end1 plen)))))

  (declare str-ends-with? (String * String -> Boolean))
  (define (str-ends-with? text suffix)
    (lisp (-> Boolean) (text suffix)
      (cl:let ((tlen (cl:length text))
               (slen (cl:length suffix)))
        (cl:and (cl:<= slen tlen)
                (cl:string= text suffix :start1 (cl:- tlen slen))))))

  (declare str-split-once (String * String -> (Optional (Tuple String String))))
  (define (str-split-once sep text)
    "Split `text` at the first occurrence of non-empty `sep`, returning `(Some (Tuple before after))` or `None`."
    (if (str-empty? sep)
        None
        (let ((pair (lisp (-> RawVal) (sep text)
                      (cl:let ((pos (cl:search sep text)))
                        (cl:if pos
                               (cl:cons (cl:subseq text 0 pos)
                                        (cl:subseq text (cl:+ pos (cl:length sep))))
                               cl:nil)))))
          (if (lisp (-> Boolean) (pair) (cl:not (cl:null pair)))
              (Some (Tuple (lisp (-> String) (pair) (cl:car pair))
                           (lisp (-> String) (pair) (cl:cdr pair))))
              None))))

  (declare str-between (String * String * String -> (Optional (Tuple String String))))
  (define (str-between open close text)
    "Match `text` starting with non-empty `open` followed by `close`, returning `(Some (Tuple inner rest))` or `None`."
    (if (or (str-empty? open) (str-empty? close))
        None
        (cond-some
          ((after-open (str:strip-prefix open text)) (str-split-once close after-open))
          (:else None))))

  (declare valid-uuid? (String -> Boolean))
  (define (valid-uuid? s)
    "Validate strict RFC-4122 36-char UUID (`8-4-4-4-12` hex digits with `-` at indices 8, 13, 18, 23)."
    (lisp (-> Boolean) (s)
      (cl:not (cl:null (rt:valid-uuid-string-p s)))))

  (declare valid-slug? (String -> Boolean))
  (define (valid-slug? s)
    "Validate non-empty lowercase ASCII slug (`a-z`, `0-9`, `-`, `_`)."
    (lisp (-> Boolean) (s)
      (cl:not (cl:null (rt:valid-slug-string-p s)))))

  (declare parse-i64 (String -> (Optional I64)))
  (define (parse-i64 raw)
    "Strictly parse a base-10 signed 64-bit integer string within `[-2^63, 2^63 - 1]`, returning `None` on empty, junk, or overflow."
    (let ((pair (lisp (-> RawVal) (raw)
                  (cl:let* ((trimmed (cl:string-trim '(#\Space #\Tab #\Return #\Newline) raw))
                            (len (cl:length trimmed)))
                    (cl:if (cl:zerop len)
                           (cl:cons cl:nil 0)
                           (cl:multiple-value-bind (val pos)
                               (cl:parse-integer trimmed :junk-allowed cl:t)
                             (cl:if (cl:and (cl:integerp val)
                                            (cl:= pos len)
                                            (cl:typep val '(cl:signed-byte 64)))
                                    (cl:cons cl:t val)
                                    (cl:cons cl:nil 0))))))))
      (if (lisp (-> Boolean) (pair) (cl:car pair))
          (Some (lisp (-> I64) (pair) (cl:cdr pair)))
          None)))

  (declare parse-u64 (String -> (Optional U64)))
  (define (parse-u64 raw)
    "Strictly parse a base-10 unsigned 64-bit integer string within `[0, 2^64 - 1]`, returning `None` on empty, sign, junk, or overflow."
    (let ((pair (lisp (-> RawVal) (raw)
                  (cl:let* ((trimmed (cl:string-trim '(#\Space #\Tab #\Return #\Newline) raw))
                            (len (cl:length trimmed)))
                    (cl:if (cl:or (cl:zerop len)
                                  (cl:not (cl:every #'cl:digit-char-p trimmed)))
                           (cl:cons cl:nil 0)
                           (cl:multiple-value-bind (val pos)
                               (cl:parse-integer trimmed :junk-allowed cl:t)
                             (cl:if (cl:and (cl:integerp val)
                                            (cl:= pos len)
                                            (cl:typep val '(cl:unsigned-byte 64)))
                                    (cl:cons cl:t val)
                                    (cl:cons cl:nil 0))))))))
      (if (lisp (-> Boolean) (pair) (cl:car pair))
          (Some (lisp (-> U64) (pair) (cl:cdr pair)))
          None)))

  (declare parse-f64 (String -> (Optional F64)))
  (define (parse-f64 raw)
    "Strictly parse a finite base-10 floating-point string into `F64` without invoking the CL reader."
    (let ((pair (lisp (-> RawVal) (raw)
                  (rt:parse-f64-strict raw))))
      (if (lisp (-> Boolean) (pair) (cl:car pair))
          (Some (lisp (-> F64) (pair) (cl:cdr pair)))
          None)))

  (declare i64->string (I64 -> String))
  (define (i64->string n)
    (lisp (-> String) (n) (cl:write-to-string n)))

  (declare u64->string (U64 -> String))
  (define (u64->string n)
    (lisp (-> String) (n) (cl:write-to-string n)))

  (declare ufix->string (UFix -> String))
  (define (ufix->string n)
    (lisp (-> String) (n) (cl:write-to-string n)))

  (declare f64->string (F64 -> String))
  (define (f64->string f)
    (lisp (-> String) (f)
      (cl:let ((cl:*read-default-float-format* 'cl:double-float))
        (cl:format cl:nil "~A" f))))

  (declare opt-or (:a * (Optional :a) -> :a))
  (define (opt-or fallback opt)
    (match opt
      ((Some v) v)
      ((None) fallback)))

  (declare opt-some? ((Optional :a) -> Boolean))
  (define (opt-some? opt)
    (some? opt))

  (declare opt-none? ((Optional :a) -> Boolean))
  (define (opt-none? opt)
    (none? opt))

  (declare result-or (:a * (Result :e :a) -> :a))
  (define (result-or fallback res)
    (match res
      ((Ok v)  v)
      ((Err _) fallback)))

  (declare result-err-is? ((:e -> Boolean) * (Result :e :a) -> Boolean))
  (define (result-err-is? pred res)
    (match res
      ((Ok _)  False)
      ((Err e) (pred e))))

  (declare list-count ((List :a) -> UFix))
  (define (list-count xs)
    (length xs))

  (declare list-count-i64 ((List :a) -> I64))
  (define (list-count-i64 xs)
    (lisp (-> I64) (xs) (cl:length xs)))

  (declare list-count-u64 ((List :a) -> U64))
  (define (list-count-u64 xs)
    (lisp (-> U64) (xs) (cl:length xs)))

  (declare find-by ((:a -> Boolean) * (List :a) -> (Optional :a)))
  (define (find-by pred xs)
    "Return the first element in `xs` satisfying `pred`, or `None`."
    (match xs
      ((Nil) None)
      ((Cons head rest) (if (pred head) (Some head) (find-by pred rest)))))

  (declare find-key (Eq :k => (:a -> :k) * :k * (List :a) -> (Optional :a)))
  (define (find-key key-fn target xs)
    "Return the first element in `xs` whose `(key-fn item)` equals `target`, or `None`."
    (find-by (fn (item) (== (key-fn item) target)) xs))

  (define (%count-where-acc pred xs acc)
    (match xs
      ((Nil) acc)
      ((Cons head rest) (%count-where-acc pred rest (if (pred head) (+ acc 1) acc)))))

  (declare count-where ((:a -> Boolean) * (List :a) -> I64))
  (define (count-where pred xs)
    "Count elements in `xs` satisfying `pred`."
    (%count-where-acc pred xs 0))

  (declare pairs->cl-alist ((List (Tuple String String)) -> RawVal))
  (define (pairs->cl-alist pairs)
    "Convert a Coalton `(List (Tuple String String))` into a CL alist `((k . v) ...)` for FFI."
    (match pairs
      ((Nil) (lisp (-> RawVal) () cl:nil))
      ((Cons (Tuple k v) rest)
       (let ((rest-alist (pairs->cl-alist rest)))
         (lisp (-> RawVal) (k v rest-alist) (cl:cons (cl:cons k v) rest-alist))))))

  ;; ---------------------------------------------------------------------------
  ;; 5-Channel `Exit :e :a`
  ;; ---------------------------------------------------------------------------

  (derive Eq)
  (define-type (Exit :e :a)
    "5-channel outcome mirroring `crates/effect::Exit<A, E>`."
    (Succeeded :a)
    (Failed :e)
    (Defected String)
    Interrupted
    (FinalizationFailed String))

  (declare exit-succeeded? ((Exit :e :a) -> Boolean))
  (define (exit-succeeded? ex)
    (match ex
      ((Succeeded _) True)
      (_ False)))

  (declare exit-failed? ((Exit :e :a) -> Boolean))
  (define (exit-failed? ex)
    (match ex
      ((Failed _) True)
      (_ False)))

  (declare exit-defected? ((Exit :e :a) -> Boolean))
  (define (exit-defected? ex)
    (match ex
      ((Defected _) True)
      (_ False)))

  (declare exit-interrupted? ((Exit :e :a) -> Boolean))
  (define (exit-interrupted? ex)
    (match ex
      ((Interrupted) True)
      (_ False)))

  (declare exit-finalization-failed? ((Exit :e :a) -> Boolean))
  (define (exit-finalization-failed? ex)
    (match ex
      ((FinalizationFailed _) True)
      (_ False)))

  (declare exit-map ((:a -> :b) * (Exit :e :a) -> (Exit :e :b)))
  (define (exit-map f ex)
    (match ex
      ((Succeeded a) (Succeeded (f a)))
      ((Failed e) (Failed e))
      ((Defected msg) (Defected msg))
      ((Interrupted) Interrupted)
      ((FinalizationFailed msg) (FinalizationFailed msg))))

  (declare exit-map-error ((:e -> :e2) * (Exit :e :a) -> (Exit :e2 :a)))
  (define (exit-map-error f ex)
    (match ex
      ((Succeeded a) (Succeeded a))
      ((Failed e) (Failed (f e)))
      ((Defected msg) (Defected msg))
      ((Interrupted) Interrupted)
      ((FinalizationFailed msg) (FinalizationFailed msg))))

  (define-instance (Functor (Exit :e))
    (define (map f ex)
      (exit-map f ex)))

  (define-instance (Bifunctor Exit)
    (define (bimap fe fa ex)
      (match ex
        ((Succeeded a) (Succeeded (fa a)))
        ((Failed e) (Failed (fe e)))
        ((Defected msg) (Defected msg))
        ((Interrupted) Interrupted)
        ((FinalizationFailed msg) (FinalizationFailed msg)))))

  (declare exit-fold ((:a -> :out) * (:e -> :out) * (String -> :out) * (Void -> :out) * (String -> :out) * (Exit :e :a) -> :out))
  (define (exit-fold on-ok on-fail on-defect on-interrupt on-fin-fail ex)
    "Exhaustively fold all 5 channels of `Exit :e :a`."
    (match ex
      ((Succeeded a) (on-ok a))
      ((Failed e) (on-fail e))
      ((Defected msg) (on-defect msg))
      ((Interrupted) (on-interrupt))
      ((FinalizationFailed msg) (on-fin-fail msg))))

  (declare exit-to-result ((Exit :e :a) -> (Result (Exit :e :a) :a)))
  (define (exit-to-result ex)
    (match ex
      ((Succeeded a) (Ok a))
      (other (Err other))))

  (declare exit-from-result ((Result :e :a) -> (Exit :e :a)))
  (define (exit-from-result r)
    (match r
      ((Ok a) (Succeeded a))
      ((Err e) (Failed e))))

  (declare exit-or-else ((Exit :e :a) * :a -> :a))
  (define (exit-or-else ex fallback)
    (match ex
      ((Succeeded a) a)
      (_ fallback)))

  ;; Bridge inspector called by `effect-internal` trampoline (ZERO repr assumptions!)
  (declare %inspect-exit ((Exit :e :a) -> RawVal))
  (define (%inspect-exit ex)
    (match ex
      ((Succeeded a) (lisp (-> RawVal) (a) (cl:cons :succeeded a)))
      ((Failed e) (lisp (-> RawVal) (e) (cl:cons :failed e)))
      ((Defected msg) (lisp (-> RawVal) (msg) (cl:cons :defected msg)))
      ((Interrupted) (lisp (-> RawVal) () (cl:cons :interrupted cl:nil)))
      ((FinalizationFailed msg) (lisp (-> RawVal) (msg) (cl:cons :finalization-failed msg)))))

  (declare %register-exit-runtime (Void -> Unit))
  (define (%register-exit-runtime)
    (let ((s (the (RawVal -> (Exit RawVal RawVal)) Succeeded))
          (f (the (RawVal -> (Exit RawVal RawVal)) Failed))
          (d (the (String -> (Exit RawVal RawVal)) Defected))
          (i (the (Exit RawVal RawVal) Interrupted))
          (ff (the (String -> (Exit RawVal RawVal)) FinalizationFailed))
          (insp (the ((Exit RawVal RawVal) -> RawVal) %inspect-exit))
          (ok-fn (the (RawVal -> (Result I32 RawVal)) Ok))
          (err-fn (the (I32 -> (Result I32 RawVal)) Err)))
      (progn
        (lisp (-> RawVal) (s f d i ff insp)
          (rt:register-exit-kit s f d i ff insp))
        (lisp (-> RawVal) (ok-fn err-fn)
          (rt:register-result-kit ok-fn err-fn))
        Unit))))

(cl:eval-when (:load-toplevel :execute)
  (coalton (%register-exit-runtime)))
