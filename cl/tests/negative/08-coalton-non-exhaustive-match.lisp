;;;; Negative Proof #8: Missing ADT variant arm in `match` on `OrderState`.
;;;;
;;;; Enforcing layer: Coalton 0.2 exhaustiveness checker (`source-warning`, causing
;;;; SBCL `compile-file` `failure-p = T`).
;;;; Expected compile-time diagnostic substring: "non-exhaustive match"

(cl:defpackage #:mandrill-neg-08
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)))

(cl:in-package #:mandrill-neg-08)

(eff:def-enum OrderState (:json cl:nil :sql cl:nil :html cl:nil)
  (OrderPending :pending)
  (OrderPaid    :paid)
  (OrderShipped :shipped))

;; Deliberate compile-time error: omits the `OrderShipped` variant arm.
(eff:def-fn bad-order-state-label ((st OrderState) -> :string)
  (match st
    ((OrderPending) "pending")
    ((OrderPaid)    "paid")))
