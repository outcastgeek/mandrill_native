;;;; Negative Proof #18: Deliberate C-ABI struct layout drift rejected by `abi-check.lisp`.
;;;;
;;;; Enforcing layer: `cl/mandrill_ffi/abi-check.lisp` (`verify-struct-size!`).
;;;; Expected compile-time diagnostic substring: "Mandrill C-ABI layout mismatch"

(cl:defpackage #:mandrill-neg-18
  (:use #:cl))

(cl:in-package #:mandrill-neg-18)

;; Deliberate compile/load-time ABI drift: `MandrillEvent` is 64 bytes, not 999 bytes.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (defconstant +deliberate-wrong-event-bytes+ 999)
  (mandrill-ffi:verify-struct-size!
   "MandrillEvent"
   '(:struct mandrill-ffi:mandrill-event)
   +deliberate-wrong-event-bytes+))
