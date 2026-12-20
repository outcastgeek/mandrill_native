;;;; Negative Proof #7: Passing nominal `OrderId` where nominal `UserId` is expected.
;;;;
;;;; Enforcing layer: Coalton 0.2 Hindley-Milner typechecker.
;;;; Expected compile-time diagnostic substring: "Type mismatch"

(cl:defpackage #:mandrill-neg-07
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)))

(cl:in-package #:mandrill-neg-07)

(eff:def-id UserId :string :prefix user-id)
(eff:def-id OrderId :string :prefix order-id)

(eff:def-fn accept-user-id ((uid UserId) -> :string)
  (user-id-raw uid))

;; Deliberate compile-time error: passing `OrderId` to a function requiring `UserId`.
(eff:def-fn bad-pass-order-id ((oid OrderId) -> :string)
  (accept-user-id oid))
