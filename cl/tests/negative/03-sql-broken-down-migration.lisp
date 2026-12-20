;;;; Negative Proof #3: Reversible migration with broken `:down` SQL.
;;;;
;;;; Enforcing layer: `libmandrill_comptime_v1` (`effect_sql::SqlMigrator`
;;;; trailing reversibility round-trip `up -> plan_down -> down -> up`).
;;;; Expected compile-time diagnostic substring: "migration v1 (Apply)"

(cl:defpackage #:mandrill-neg-03
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:sql #:effect-sql)))

(cl:in-package #:mandrill-neg-03)

;; Deliberate compile-time error: manual `:down` drops a nonexistent table instead of `neg03_tmp`.
(sql:def-migrations *neg-03-broken-down-migrations*
  (1 :neg03-broken-down
     (:create-table :neg03-tmp (:id :integer :pk))
     :down "DROP TABLE neg03_wrong_table"))
