;;;; cl/effect_otel/effect-otel.asd
;;;;
;;;; Coalton 0.2 unified observability: OpenTelemetry W3C TraceContext spans,
;;;; attributes, events, header propagation, structured trace-correlated logs,
;;;; metrics forwarding, and async OTel flush mirroring `crates/effect_otel` +
;;;; `crates/effect_tracing`, routed strictly through `mandrill-ffi:otel-*` and
;;;; `effect:await-runtime-op` -> `libmandrill_runtime` (ZERO raw `cffi`).

(asdf:defsystem "effect-otel"
  :description "Statically typed OpenTelemetry W3C TraceContext spans, propagation, correlated logs, metrics, and async EventRing flush over libmandrill_runtime."
  :version "0.1.0"
  :depends-on ("coalton"
               "effect"
               "mandrill-ffi")
  :serial t
  :components
  ((:file "package")
   (:file "otel")))
