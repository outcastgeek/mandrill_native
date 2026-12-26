;;;; cl/formal/kernel-compat.lisp
;;;;
;;;; Minimal ANSI Common Lisp shim (`#-acl2`) enabling guard-verified pure ACL2
;;;; kernel books under `cl/formal/kernels/` to compile natively in SBCL with
;;;; ZERO bytes of ACL2 ever loaded or linked into `dist/bin/*`.

#-acl2
(cl:defpackage #:mandrill-formal-kernels
  (:use #:cl)
  (:export
   ;; Domain 1: Cross-boundary HTTP / Stream / WS / Fiber lifecycle kernel
   #:lifecycle-state-p
   #:make-lifecycle-state
   #:initial-lifecycle-state
   #:lifecycle-event-p
   #:lifecycle-step
   #:lifecycle-step-next-state
   #:lifecycle-step-actions
   #:lifecycle-step-valid-p
   #:lifecycle-run-trace
   #:lifecycle-state-request-phase
   #:lifecycle-state-fiber-phase
   #:lifecycle-state-stream-wire
   #:lifecycle-state-active-occupied-p
   #:lifecycle-state-fiber-tracked-p
   #:lifecycle-state-ws-open-p
   #:lifecycle-state-settled-count
   ;; Domain 3: Pyramid 2.0 ACLHelper & ISecurityPolicy kernel
   #:eval-acl-list-opt
   #:eval-acl-lineage-opt
   #:acl-permits-list
   #:acl-permits-lineage
   #:principals-allowed-by-permission-lineage
   #:policy-permits-decision
   ;; Domain 4: Deterministic Kahn topological sort kernel
   #:topo-sort-kernel
   ;; Domain 5: Regional memory budget algebra kernel
   #:budget-per-slot-kernel
   #:budget-pct-allocations-kernel
   #:budget-assert-floor-kernel
   ;; Domain 7: Cross-FFI runtime, cancellation, orphan-event cleanup & seal kernel
   #:orphan-event-cleanup-action
   #:resource-kind->release-action
   #:ffi-rt-state-p
   #:initial-ffi-rt-state
   #:ffi-rt-can-submit-p
   #:ffi-rt-submit-op
   #:ffi-rt-cancel-op
   #:ffi-rt-signal-task-only
   #:ffi-rt-join-task
   #:ffi-rt-deliver-completion
   #:ffi-rt-release-resource
   #:ffi-rt-request-shutdown
   #:ffi-rt-drain-join-all
   #:ffi-rt-seal-memory
   ;; Domain 8: Cross-FFI RFC 6265bis identity policy, overrides & CSRF binding kernel
   #:valid-rfc6265-cookie-name-p
   #:valid-cookie-path-p
   #:idp-cookie-secure
   #:validate-identity-policy-config
   #:resolve-cookie-secure-override
   #:apply-deployment-identity-overrides
   #:csrf-verify-decision
   ;; Domain 9: Cross-FFI two-phase buffer sizing & linear handle slab kernel
   #:write-out-bytes-step
   #:two-phase-read-driver
   #:prechecked-mutating-ffi-call
   #:html-sink-checkpoint-step
   #:html-sink-rollback-step
   #:html-sink-finish-step
   #:html-sink-release-step
   ;; Domain 13: Per-crate tracing filter directives & atomic reload kernel
   #:parse-tracing-level-token
   #:valid-tracing-target-p
   #:normalize-filter-rules
   #:parse-tracing-directives
   #:tracing-target-matches-prefix-p
   #:filter-allows-p
   #:reload-filter-atomic
   ;; Domain 14: OTel policy, LogRouting, traceparent, redaction & metric kernel
   #:validate-batch-limits
   #:validate-shutdown-policy
   #:validate-telemetry-config
   #:trace-layer-accepts-p
   #:log-bridge-accepts-p
   #:route-tracing-metadata
   #:validate-traceparent-bytes
   #:format-traceparent-bytes
   #:redact-record-atomic
   #:metric-latency-exact
   #:metric-admit-descriptor-series
   ;; Domain 15: Universal EventRing in-flight tracking & trace correlation kernel
   #:ert-subsystem-p
   #:ert-trace-ctx-p
   #:make-ert-trace-ctx
   #:ert-trace-hi
   #:ert-trace-lo
   #:ert-span-id
   #:ert-event-trace-ctx
   #:ert-state-p
   #:ert-initial-state
   #:ert-submit-op
   #:ert-enqueue-event
   #:ert-dequeue-event
   #:ert-cancel-op
   #:ert-shutdown
   #:ert-ring-depth-valid-p
   #:ert-inflight-count
   #:ert-ring-depth
   #:ert-phase
   #:ert-inflight
   #:ert-ring-queue
   #:ert-live-resources
   #:ert-audit-log))

#-acl2
(cl:in-package #:mandrill-formal-kernels)

#-acl2
(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:declaim (cl:declaration xargs))
  (cl:defmacro include-book (cl:&rest args) (cl:declare (cl:ignore args)) '(cl:progn))
  (cl:defmacro local (cl:&rest forms) (cl:declare (cl:ignore forms)) '(cl:progn))
  (cl:defmacro in-theory (cl:&rest args) (cl:declare (cl:ignore args)) '(cl:progn))
  (cl:defmacro defthm (cl:&rest args) (cl:declare (cl:ignore args)) '(cl:progn))
  (cl:defmacro defthmd (cl:&rest args) (cl:declare (cl:ignore args)) '(cl:progn))
  (cl:defmacro verify-guards (cl:&rest args) (cl:declare (cl:ignore args)) '(cl:progn))
  (cl:defmacro mbe (cl:&key logic exec) (cl:declare (cl:ignore logic)) exec)
  (cl:defun natp (x) (cl:and (cl:integerp x) (cl:>= x 0)))
  (cl:defun posp (x) (cl:and (cl:integerp x) (cl:> x 0)))
  (cl:defun nfix (x) (cl:if (cl:and (cl:integerp x) (cl:>= x 0)) x 0))
  (cl:defun ifix (x) (cl:if (cl:integerp x) x 0))
  (cl:defun len (x) (cl:if (cl:consp x) (cl:length x) 0))
  (cl:defun booleanp (x) (cl:or (cl:eq x cl:t) (cl:eq x cl:nil)))
  (cl:defun true-listp (x) (cl:or (cl:null x) (cl:and (cl:consp x) (cl:null (cl:cdr (cl:last x))))))
  (cl:defun string-listp (x) (cl:and (true-listp x) (cl:every #'cl:stringp x)))
  (cl:defun member-equal (x lst) (cl:member x lst :test #'cl:equal))
  (cl:defun assoc-equal (k alist) (cl:assoc k alist :test #'cl:equal)))
