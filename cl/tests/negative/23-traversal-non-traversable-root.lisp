;;;; Negative Proof #23: Passing a non-`Traversable` root to `mer:traverse-typed-root`.
;;;;
;;;; Enforcing layer: Coalton 0.2 typeclass resolver against `cl/mer/traversal.lisp` (`Traversable`).
;;;; Expected compile-time diagnostic substring: "Unknown instance"

(cl:defpackage #:mandrill-neg-23
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:mer #:mer)))

(cl:in-package #:mandrill-neg-23)

(eff:def-record NonTraversableRoot (:prefix ntr :accessors cl:nil)
  (:ntr-label :string))

;; Deliberate compile-time error: `NonTraversableRoot` does not implement `mer:Traversable`.
(eff:def-fn bad-traverse-root ((root NonTraversableRoot)
                               -> (eff:Effect mer:MerEnv mer:MerError (mer:TraversalOutcome NonTraversableRoot)))
  (mer:traverse-typed-root root "/articles/hello"))
