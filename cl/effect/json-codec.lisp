;;;; cl/effect/json-codec.lisp
;;;;
;;;; Thin binary TLV decoder over Rust `mandrill_effect_json_parse` (`serde_json`),
;;;; replacing the hand-written CL RFC 8259 parser (zero third-party CL JSON libs).

(in-package #:effect-internal)

;; Compact binary TLV wire tags matching `crates/mandrill_runtime/src/effect_ops.rs`
(defconstant +json-tlv-null+   0)
(defconstant +json-tlv-bool+   1)
(defconstant +json-tlv-int+    2)
(defconstant +json-tlv-float+  3)
(defconstant +json-tlv-string+ 4)
(defconstant +json-tlv-array+  5)
(defconstant +json-tlv-object+ 6)

(defun %tlv-u32-le (octets pos)
  (logior (aref octets pos)
          (ash (aref octets (+ pos 1)) 8)
          (ash (aref octets (+ pos 2)) 16)
          (ash (aref octets (+ pos 3)) 24)))

(defun %tlv-u64-le (octets pos)
  (logior (%tlv-u32-le octets pos)
          (ash (%tlv-u32-le octets (+ pos 4)) 32)))

(defun %tlv-i64-le (octets pos)
  (let ((u (%tlv-u64-le octets pos)))
    (if (logbitp 63 u) (- u (ash 1 64)) u)))

(defun %tlv-f64-le (octets pos)
  "Decode an IEEE-754 little-endian 64-bit float cleanly via CFFI `mem-ref :double`."
  (cffi:with-foreign-object (buf :uint8 8)
    (dotimes (i 8)
      (setf (cffi:mem-aref buf :uint8 i) (aref octets (+ pos i))))
    (cffi:mem-ref buf :double)))

(defun %tlv-decode-value (octets pos len)
  (when (>= pos len)
    (error "Truncated Rust JSON TLV buffer at offset ~D" pos))
  (let ((tag (aref octets pos)))
    (incf pos)
    (cond
      ((= tag +json-tlv-null+)
       (values (cons :null nil) pos))
      ((= tag +json-tlv-bool+)
       (values (cons :bool (not (zerop (aref octets pos)))) (1+ pos)))
      ((= tag +json-tlv-int+)
       (values (cons :int (%tlv-i64-le octets pos)) (+ pos 8)))
      ((= tag +json-tlv-float+)
       (values (cons :float (%tlv-f64-le octets pos)) (+ pos 8)))
      ((= tag +json-tlv-string+)
       (let* ((slen (%tlv-u32-le octets pos))
              (start (+ pos 4))
              (end (+ start slen)))
         (values (cons :string (babel:octets-to-string octets :start start :end end :encoding :utf-8))
                 end)))
      ((= tag +json-tlv-array+)
       (let ((count (%tlv-u32-le octets pos))
             (items nil))
         (incf pos 4)
         (loop repeat count do
           (multiple-value-bind (item next-pos) (%tlv-decode-value octets pos len)
             (push item items)
             (setf pos next-pos)))
         (values (cons :array (nreverse items)) pos)))
      ((= tag +json-tlv-object+)
       (let ((count (%tlv-u32-le octets pos))
             (pairs nil))
         (incf pos 4)
         (loop repeat count do
           (let* ((klen (%tlv-u32-le octets pos))
                  (kstart (+ pos 4))
                  (kend (+ kstart klen))
                  (key (babel:octets-to-string octets :start kstart :end kend :encoding :utf-8)))
             (multiple-value-bind (val next-pos) (%tlv-decode-value octets kend len)
               (push (cons key val) pairs)
               (setf pos next-pos))))
         (values (cons :object (nreverse pairs)) pos)))
      (t
       (error "Unknown Rust JSON TLV tag ~D at offset ~D" tag (1- pos))))))

(defun parse-json-to-ast (str max-depth)
  "Strictly parse RFC 8259 JSON string `str` via Rust `mandrill_effect_json_parse` within `max-depth`.
Returns `(cons :ok ast)` or `(cons :error msg)`."
  (handler-case
      (progn
        (unless (and (integerp max-depth) (>= max-depth 1))
          (error "JSON parse max-depth must be >= 1, got ~S" max-depth))
        (multiple-value-bind (status octets)
            (mandrill-ffi:effect-json-parse str max-depth)
          (if (and (= status mandrill-ffi:+mandrill-status-ok+) octets)
              (multiple-value-bind (ast next-pos) (%tlv-decode-value octets 0 (length octets))
                (declare (ignore next-pos))
                (cons :ok ast))
              (cons :error (format nil "Rust JSON parse failed (status=~D)" status)))))
    (error (c)
      (cons :error (princ-to-string c)))))

(defun parse-json-to-ast-comptime (str max-depth)
  "Strictly parse RFC 8259 JSON string `str` at compile time via host `libmandrill_comptime_v1`.
Returns `(cons :ok ast)` or `(cons :error msg)`."
  (handler-case
      (progn
        (unless (and (integerp max-depth) (>= max-depth 1))
          (error "JSON parse max-depth must be >= 1, got ~S" max-depth))
        (multiple-value-bind (octets status diag)
            (mandrill-ffi:comptime-parse-json-tlv str max-depth)
          (if (and (= status mandrill-ffi:+comptime-ok+) octets)
              (multiple-value-bind (ast next-pos) (%tlv-decode-value octets 0 (length octets))
                (declare (ignore next-pos))
                (cons :ok ast))
              (cons :error (or diag (format nil "Rust comptime JSON parse failed (status=~D)" status))))))
    (error (c)
      (cons :error (princ-to-string c)))))
