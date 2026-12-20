;;;; Negative Proof #1: Turso SQL unknown column in `effect-sql:def-turso-query`.
;;;;
;;;; Enforcing layer: `libmandrill_comptime_v1` (`sqlx::Executor::describe` against
;;;; ephemeral migrated `:memory:` Turso database).
;;;; Expected compile-time diagnostic substring: "SQL describe failed"

(cl:defpackage #:mandrill-neg-01
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:sql #:effect-sql)))

(cl:in-package #:mandrill-neg-01)

(sql:def-migrations *neg-01-migrations*
  (1 :create-neg01-items
     (:create-table :neg01-items
       (:id    :integer :pk)
       (:slug  :text    :not-null :unique)
       (:title :text    :not-null))))

;; Deliberate compile-time error: column `bogus_col` does not exist on `neg01_items`.
(sql:with-migrations *neg-01-migrations*
  (sql:def-turso-query %neg-01-unknown-column-query
    :params ((:slug :string))
    :row    sql:SqlRow
    :select (:bogus-col)
    :from   :neg01-items
    :where  (:= :slug :$slug)))
