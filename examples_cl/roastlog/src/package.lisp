;;;; package.lisp
(mer:def-app-package #:roastlog
  (:local-nicknames
   (#:tokio #:effect-tokio)
   (#:rayon #:effect-rayon)))
