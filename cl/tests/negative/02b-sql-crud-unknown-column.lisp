;;;; Negative Proof #2b: Unknown column in `effect-sql:def-insert` CRUD macro.
;;;;
;;;; Enforcing layer: `cl/effect_sql/macros.lisp` -> `libmandrill_comptime_v1`
;;;; (`sqlx::Executor::describe` against ephemeral migrated `:memory:` Turso database).
;;;; Expected compile-time diagnostic substring: "SQL describe failed"

(cl:defpackage #:mandrill-neg-02b
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:sql #:effect-sql)))

(cl:in-package #:mandrill-neg-02b)

(sql:def-migrations *neg-02b-migrations*
  (1 :create-neg02b-items
     (:create-table :neg02b-items
       (:id    :integer :pk)
       (:slug  :text    :not-null :unique)
       (:title :text    :not-null))))

;; Deliberate compile-time error: column `bogus_column` does not exist on `neg02b_items`.
(sql:with-migrations *neg-02b-migrations*
  (sql:def-insert %neg-02b-unknown-insert-column
    :table   :neg02b-items
    :columns ((:bogus-column :string))))
