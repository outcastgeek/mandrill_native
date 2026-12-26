;;;; roastlog.asd
(asdf:defsystem "roastlog"
  :description "Roastlog specialty coffee roastery application built on cl/mer"
  :depends-on ("mer" "effect-tokio" "effect-rayon" "effect-otel" "effect-cms")
  :pathname "src/"
  :serial t
  :components ((:file "package")
               (:file "app")))

