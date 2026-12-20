;;;; Negative Proof #2: Unknown named `:param` in `effect-sql:def-turso-query`.
;;;;
;;;; Enforcing layer: `cl/effect_sql/macros.lisp` (`rewrite-named-sql-params`).
;;;; Expected compile-time diagnostic substring: "Unknown named SQL parameter :typo_param"

(cl:defpackage #:mandrill-neg-02
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:sql #:effect-sql)))

(cl:in-package #:mandrill-neg-02)

(sql:def-migrations *neg-02-migrations*
  (1 :create-neg02-items
     (:create-table :neg02-items
       (:id   :integer :pk)
       (:slug :text    :not-null :unique))))

;; Deliberate compile-time error: `:$typo_param` is not declared in `:params`.
(sql:with-migrations *neg-02-migrations*
  (sql:def-turso-query %neg-02-unknown-named-param-query
    :params ((:slug :string))
    :row    sql:SqlRow
    :select (:id)
    :from   :neg02-items
    :where  (:= :slug :$typo_param)))
