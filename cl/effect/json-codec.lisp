;;;; cl/effect/json-codec.lisp
;;;;
;;;; Thin binary TLV decoder over Rust `mandrill_effect_json_parse` /
;;;; `mandrill_effect_json_parse_ex` / `mandrill_comptime_parse_json_tlv_v1`.
;;;;
;;;; Every TLV buffer is validated fail-closed BEFORE decoding via the ACL2
;;;; Domain 17 guard-verified kernel `mandrill-formal-kernels:tlv-validate-buffer`
;;;; (checking tags 0..6, bounds, `max-depth`, and rejecting trailing bytes), and
;;;; every individual slice read in `%tlv-decode-value` is guarded via
;;;; `mandrill-formal-kernels:tlv-check-slice-bounds`.

(in-package #:effect-internal)

;; Compact binary TLV wire tags matching `crates/mandrill_runtime/src/effect_data_ops.rs`
(defconstant +json-tlv-null+   0)
(defconstant +json-tlv-bool+   1)
(defconstant +json-tlv-int+    2)
(defconstant +json-tlv-float+  3)
(defconstant +json-tlv-string+ 4)
(defconstant +json-tlv-array+  5)
(defconstant +json-tlv-object+ 6)

(defun %tlv-require-slice (pos needed len context)
  (unless (mandrill-formal-kernels:tlv-check-slice-bounds pos needed len)
    (error "ACL2 TLV bounds check failed (~A): need ~D bytes at offset ~D (len ~D)"
           context needed pos len)))

(defun %tlv-u32-le (octets pos len)
  (%tlv-require-slice pos 4 len "u32")
  (logior (aref octets pos)
          (ash (aref octets (+ pos 1)) 8)
          (ash (aref octets (+ pos 2)) 16)
          (ash (aref octets (+ pos 3)) 24)))

(defun %tlv-u64-le (octets pos len)
  (%tlv-require-slice pos 8 len "u64")
  (logior (%tlv-u32-le octets pos len)
          (ash (%tlv-u32-le octets (+ pos 4) len) 32)))

(defun %tlv-i64-le (octets pos len)
  (let ((u (%tlv-u64-le octets pos len)))
    (if (logbitp 63 u) (- u (ash 1 64)) u)))

(defun %tlv-f64-le (octets pos len)
  "Decode an IEEE-754 little-endian 64-bit float cleanly via CFFI `mem-ref :double`."
  (%tlv-require-slice pos 8 len "f64")
  (cffi:with-foreign-object (buf :uint8 8)
    (dotimes (i 8)
      (setf (cffi:mem-aref buf :uint8 i) (aref octets (+ pos i))))
    (cffi:mem-ref buf :double)))

(defun %tlv-decode-value (octets pos len)
  (%tlv-require-slice pos 1 len "tag")
  (let ((tag (aref octets pos)))
    (incf pos)
    (cond
      ((= tag +json-tlv-null+)
       (values (cons :null nil) pos))
      ((= tag +json-tlv-bool+)
       (%tlv-require-slice pos 1 len "bool")
       (values (cons :bool (not (zerop (aref octets pos)))) (1+ pos)))
      ((= tag +json-tlv-int+)
       (values (cons :int (%tlv-i64-le octets pos len)) (+ pos 8)))
      ((= tag +json-tlv-float+)
       (values (cons :float (%tlv-f64-le octets pos len)) (+ pos 8)))
      ((= tag +json-tlv-string+)
       (let* ((slen (%tlv-u32-le octets pos len))
              (start (+ pos 4))
              (end (+ start slen)))
         (%tlv-require-slice start slen len "string")
         (values (cons :string (babel:octets-to-string octets :start start :end end :encoding :utf-8))
                 end)))
      ((= tag +json-tlv-array+)
       (let ((count (%tlv-u32-le octets pos len))
             (items nil))
         (incf pos 4)
         (%tlv-require-slice pos count len "array-elements")
         (loop repeat count do
           (multiple-value-bind (item next-pos) (%tlv-decode-value octets pos len)
             (push item items)
             (setf pos next-pos)))
         (values (cons :array (nreverse items)) pos)))
      ((= tag +json-tlv-object+)
       (let ((count (%tlv-u32-le octets pos len))
             (pairs nil))
         (incf pos 4)
         (%tlv-require-slice pos (* 5 count) len "object-entries")
         (loop repeat count do
           (let* ((klen (%tlv-u32-le octets pos len))
                  (kstart (+ pos 4))
                  (kend (+ kstart klen)))
             (%tlv-require-slice kstart klen len "object-key")
             (let ((key (babel:octets-to-string octets :start kstart :end kend :encoding :utf-8)))
               (multiple-value-bind (val next-pos) (%tlv-decode-value octets kend len)
                 (push (cons key val) pairs)
                 (setf pos next-pos)))))
         (values (cons :object (nreverse pairs)) pos)))
      (t
       (error "Unknown Rust JSON TLV tag ~D at offset ~D" tag (1- pos))))))

(defun validate-and-decode-json-tlv (octets max-depth)
  "Validate full TLV byte buffer OCTETS via ACL2 Domain 17 `tlv-validate-buffer`
(checking bounds, tags, `max-depth`, and rejecting trailing bytes) before decoding."
  (handler-case
      (progn
        (unless (and (integerp max-depth) (>= max-depth 1))
          (return-from validate-and-decode-json-tlv
            (cons :error (format nil "JSON TLV max-depth must be >= 1, got ~S" max-depth))))
        (let* ((byte-list (loop for b across octets collect b))
               (check (mandrill-formal-kernels:tlv-validate-buffer byte-list max-depth)))
          (unless (eq (first check) :ok)
            (return-from validate-and-decode-json-tlv
              (cons :error (format nil "ACL2 TLV validation failed (~S at offset ~D)"
                                   (second check) (third check)))))
          (let ((total-len (length octets)))
            (multiple-value-bind (ast next-pos) (%tlv-decode-value octets 0 total-len)
              (unless (= next-pos total-len)
                (return-from validate-and-decode-json-tlv
                  (cons :error (format nil "Trailing bytes in JSON TLV at offset ~D (len ~D)"
                                       next-pos total-len))))
              (cons :ok ast)))))
    (error (c)
      (cons :error (princ-to-string c)))))

(defun parse-json-to-ast (str max-depth)
  "Strictly parse RFC 8259 JSON string `str` via Rust `mandrill_effect_json_parse` within `max-depth`,
validating the returned binary TLV via ACL2 Domain 17 `tlv-validate-buffer` before decoding.
Returns `(cons :ok ast)` or `(cons :error msg)`."
  (handler-case
      (progn
        (unless (and (integerp max-depth) (>= max-depth 1))
          (error "JSON parse max-depth must be >= 1, got ~S" max-depth))
        (multiple-value-bind (status octets)
            (mandrill-ffi:effect-json-parse str max-depth)
          (if (and (= status mandrill-ffi:+mandrill-status-ok+) octets)
              (validate-and-decode-json-tlv octets max-depth)
              (cons :error (format nil "Rust JSON parse failed (status=~D)" status)))))
    (error (c)
      (cons :error (princ-to-string c)))))

(defun parse-json-ex-to-ast (runtime-handle str max-bytes max-depth error-mode unknown-fields dup-fields)
  "Strictly parse JSON via Rust regional `PreparedJsonParserPool` (`mandrill_effect_json_parse_ex`),
validating the returned TLV buffer via ACL2 Domain 17 `tlv-validate-buffer` before decoding.
Returns `(values status ast-or-error-string)`."
  (cond
    ((not (and (integerp max-bytes) (>= max-bytes 1)))
     (values mandrill-ffi:+mandrill-status-invalid-config+ "json-parse-ex: max-bytes must be >= 1"))
    ((not (and (integerp max-depth) (>= max-depth 1)))
     (values mandrill-ffi:+mandrill-status-invalid-config+ "json-parse-ex: max-depth must be >= 1"))
    (t
     (multiple-value-bind (status octets)
         (mandrill-ffi:effect-json-parse-ex
          runtime-handle str max-bytes max-depth error-mode unknown-fields dup-fields)
       (if (and (= status mandrill-ffi:+mandrill-status-ok+) octets)
           (let ((decoded (validate-and-decode-json-tlv octets max-depth)))
             (if (eq (car decoded) :ok)
                 (values mandrill-ffi:+mandrill-status-ok+ (cdr decoded))
                 (values mandrill-ffi:+mandrill-status-protocol-error+ (cdr decoded))))
           (values status nil))))))

(defun parse-json-to-ast-comptime (str max-depth)
  "Strictly parse RFC 8259 JSON string `str` at compile time via host `libmandrill_comptime_v1`,
validating the returned binary TLV via ACL2 Domain 17 `tlv-validate-buffer` before decoding.
Returns `(cons :ok ast)` or `(cons :error msg)`."
  (handler-case
      (progn
        (unless (and (integerp max-depth) (>= max-depth 1))
          (error "JSON parse max-depth must be >= 1, got ~S" max-depth))
        (multiple-value-bind (octets status diag)
            (mandrill-ffi:comptime-parse-json-tlv str max-depth)
          (if (and (= status mandrill-ffi:+comptime-ok+) octets)
              (validate-and-decode-json-tlv octets max-depth)
              (cons :error (or diag (format nil "Rust comptime JSON parse failed (status=~D)" status))))))
    (error (c)
      (cons :error (princ-to-string c)))))
