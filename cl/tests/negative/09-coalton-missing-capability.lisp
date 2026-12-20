;;;; Negative Proof #9: Running a `(HasSql :r)` effect in `DefaultRuntimeEnv` lacking `HasSql`.
;;;;
;;;; Enforcing layer: Coalton 0.2 typeclass resolver (`context-reduction`).
;;;; Expected compile-time diagnostic substring: "Unknown instance"

(cl:defpackage #:mandrill-neg-09
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)))

(cl:in-package #:mandrill-neg-09)

(eff:def-fn needs-sql-capability (:constraints ((eff:HasSql :r))
                                  -> (eff:Effect :r eff:RuntimeError :unit))
  (eff:eff-asks (fn (env) (progn (eff:sql-handle env) Unit))))

;; Deliberate compile-time error: `DefaultRuntimeEnv` does not implement `effect:HasSql`.
(eff:def-fn bad-run-without-sql ((env eff:DefaultRuntimeEnv)
                                 -> (eff:Exit eff:RuntimeError :unit))
  (eff:run-effect-sync (needs-sql-capability) env))
