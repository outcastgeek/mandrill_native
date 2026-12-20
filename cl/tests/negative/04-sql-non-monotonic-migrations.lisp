;;;; Negative Proof #4: Non-monotonic migration versions (`v2` before `v1`).
;;;;
;;;; Enforcing layer: `libmandrill_comptime_v1` (`build_migration_catalog`).
;;;; Expected compile-time diagnostic substring: "migration versions must be strictly increasing"

(cl:defpackage #:mandrill-neg-04
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:sql #:effect-sql)))

(cl:in-package #:mandrill-neg-04)

;; Deliberate compile-time error: version 1 follows version 2.
(sql:def-migrations *neg-04-non-monotonic-migrations*
  (2 :neg04-second-first (:create-table :neg04-m2 (:id :integer :pk)))
  (1 :neg04-first-second (:create-table :neg04-m1 (:id :integer :pk))))
