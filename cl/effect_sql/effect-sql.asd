;;;; cl/effect_sql/effect-sql.asd
;;;;
;;;; Statically typed Turso MVCC SQL (`BEGIN CONCURRENT` default, reversible
;;;; `SqlMigrator`, deterministic `SqlRowSet` release via `eff-bracket`, guaranteed
;;;; async rollback on all abnormal `Exit` channels, honest `SqlCommitOutcomeUnknown`,
;;;; and ~0.78 ms macroexpansion-time `sqlx::Executor::describe()` verification via
;;;; `libmandrill_comptime_v1`).

(asdf:defsystem "effect-sql"
  :description "Statically typed Turso MVCC SQL (BEGIN CONCURRENT, reversible SqlMigrator, bracketed SqlRowSet, and compile-time named-param/CRUD sqlx::Executor::describe() macros) in SBCL 2.6 + Coalton 0.2"
  :version "0.1.0"
  :depends-on ("coalton"
               "mandrill-ffi"
               "mandrill-formal-kernels"
               "effect")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components
  ((:file "package")
   (:file "types")
   (:file "ops")
   (:file "macros")))
