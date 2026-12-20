;;;; cl/effect/macros.lisp
;;;;
;;;; Minimal, transparent helpers at the CL <-> Coalton boundary:
;;;; - `effect-internal:ffi-result` — convert `(values status val)` FFI call into Coalton `(Result I32 a)`
;;;; - `effect-internal:ffi-status` — convert status-only FFI call into Coalton `(Result I32 Unit)`
;;;; - `effect:cat`                 — concise variadic string concatenation in Coalton

(in-package #:effect-internal)

(defmacro! ffi-result (form)
  "Invoke a `(values status value)` CFFI call and return Coalton `(Result I32 a)` directly."
  `(multiple-value-bind (,g!st ,g!val) ,form
     (if (zerop ,g!st)
         (make-result-ok ,g!val)
         (make-result-err ,g!st))))

(defmacro! ffi-status (form)
  "Invoke a status-only CFFI call and return Coalton `(Result I32 Unit)` directly."
  `(let ((,g!st ,form))
     (if (zerop ,g!st)
         (make-result-ok *coalton-unit*)
         (make-result-err ,g!st))))

(coalton:define-expression-macro effect:cat (&rest parts)
  "Concatenate Coalton `String` expressions concisely."
  (cond
    ((null parts) "")
    ((null (rest parts)) (first parts))
    (t `(coalton-prelude:mconcat (coalton:make-list ,@parts)))))
