;;;; Load-time zero-JSON C-ABI verification gate against `mandrill_runtime_abi_info()`.
;;;;
;;;; Asserts ABI version, pointer width, struct sizes, struct alignments, and critical
;;;; field offsets before any runtime call executes.

(in-package #:mandrill-ffi)

(define-condition mandrill-abi-mismatch-error (error)
  ((struct-name :initarg :struct-name :reader abi-mismatch-struct-name)
   (expected    :initarg :expected    :reader abi-mismatch-expected)
   (actual      :initarg :actual      :reader abi-mismatch-actual)
   (detail      :initarg :detail      :reader abi-mismatch-detail))
  (:report (lambda (c stream)
             (format stream "Mandrill C-ABI layout mismatch for ~A (~A): expected ~A, got ~A"
                     (abi-mismatch-struct-name c) (abi-mismatch-detail c)
                     (abi-mismatch-expected c) (abi-mismatch-actual c)))))

(def-rt-cfun "mandrill_runtime_abi_info" %mandrill-runtime-abi-info
  ((out-info :pointer)))

(defun %assert-abi-eq (struct-name detail expected actual)
  (unless (= actual expected)
    (error 'mandrill-abi-mismatch-error
           :struct-name struct-name :expected expected :actual actual :detail detail))
  t)

(defun verify-struct-size! (struct-name foreign-type expected-size &optional expected-align)
  (%assert-abi-eq struct-name "size_of" expected-size (cffi:foreign-type-size foreign-type))
  (when expected-align
    (%assert-abi-eq struct-name "align_of" expected-align (cffi:foreign-type-alignment foreign-type)))
  t)

(defun verify-slot-offset! (struct-name foreign-type slot-name expected-offset)
  (%assert-abi-eq (format nil "~A.~A" struct-name slot-name)
                  "offset_of"
                  expected-offset
                  (cffi:foreign-slot-offset foreign-type slot-name)))

(defun verify-runtime-abi! ()
  "Query `mandrill_runtime_abi_info()` and verify all 21 runtime + 12 comptime structs and offsets."
  (cffi:with-foreign-object (info '(:struct mandrill-abi-info))
    (%assert-abi-eq "MandrillAbiInfo" "mandrill_runtime_abi_info status"
                    +mandrill-status-ok+ (%mandrill-runtime-abi-info info))
    (cffi:with-foreign-slots ((abi-version pointer-size
                               abi-info-size abi-info-align
                               budget-config-size budget-config-align
                               demand-report-size demand-report-align
                               event-size event-align
                               error-detail-size error-detail-align
                               memory-stats-size memory-stats-align
                               shutdown-report-size shutdown-report-align
                               header-pair-size http-request-head-size http-response-head-size
                               sql-param-size sql-cell-size identity-auth-ctx-size
                               web-security-config-size otel-span-spec-size)
                              info (:struct mandrill-abi-info))
      (%assert-abi-eq "MandrillAbiInfo.abi_version" "abi_version" +mandrill-abi-version+ abi-version)
      (%assert-abi-eq "MandrillAbiInfo.pointer_size" "pointer_size" +mandrill-pointer-size+ pointer-size)
      (dolist (spec (list (list "MandrillAbiInfo"           'mandrill-abi-info           abi-info-size abi-info-align)
                          (list "MandrillBudgetConfig"      'mandrill-budget-config      budget-config-size budget-config-align)
                          (list "MandrillDemandReport"      'mandrill-demand-report      demand-report-size demand-report-align)
                          (list "MandrillEvent"             'mandrill-event              event-size event-align)
                          (list "MandrillErrorDetail"       'mandrill-error-detail       error-detail-size error-detail-align)
                          (list "MandrillMemoryStats"       'mandrill-memory-stats       memory-stats-size memory-stats-align)
                          (list "MandrillShutdownReport"    'mandrill-shutdown-report    shutdown-report-size shutdown-report-align)
                          (list "MandrillHeaderPair"        'mandrill-header-pair        header-pair-size 8)
                          (list "MandrillHttpRequestHead"   'mandrill-http-request-head  http-request-head-size 8)
                          (list "MandrillHttpResponseHead"  'mandrill-http-response-head http-response-head-size 8)
                          (list "MandrillSqlParam"          'mandrill-sql-param          sql-param-size 8)
                          (list "MandrillSqlCell"           'mandrill-sql-cell           sql-cell-size 8)
                          (list "MandrillIdentityAuthCtx"   'mandrill-identity-auth-ctx  identity-auth-ctx-size 8)
                          (list "MandrillWebSecurityConfig" 'mandrill-web-security-config web-security-config-size 8)
                          (list "MandrillOtelSpanSpec"      'mandrill-otel-span-spec     otel-span-spec-size 8)))
        (destructuring-bind (name sym sz align) spec
          (verify-struct-size! name `(:struct ,sym) sz align)))))
  (dolist (spec '(("BorrowedSlice"               mandrill-borrowed-slice       16 8)
                  ("MandrillHttpClientRequest"   mandrill-http-client-request  64 8)
                  ("MandrillRouteSpec"           mandrill-route-spec           56 8)
                  ("MandrillPipelineStageSpec"   mandrill-pipeline-stage-spec  56 8)
                  ("MandrillSqlMigrationSpec"    mandrill-sql-migration-spec   64 8)
                  ("MandrillCmsResourceSpec"     mandrill-cms-resource-spec    72 8)
                  ("MandrillCmsFormFieldSpec"    mandrill-cms-form-field-spec 280 8)
                  ("ComptimeTokioConfig"         comptime-tokio-config         40 4)
                  ("ComptimeAsgiHostCapacities"  comptime-asgi-host-capacities 84 4)
                  ("ComptimeAsgiDemandInput"     comptime-asgi-demand-input   124 4)
                  ("ComptimeTracingCapacity"     comptime-tracing-capacity     72 8)
                  ("ComptimeOtelCapacity"        comptime-otel-capacity       264 8)
                  ("ComptimeSqlCapacities"       comptime-sql-capacities       88 4)
                  ("ComptimeIdentityCapacities"  comptime-identity-capacities  52 4)
                  ("ComptimeWebCapacities"       comptime-web-capacities       72 4)
                  ("ComptimeTokioDemandInput"    comptime-tokio-demand-input   16 4)
                  ("ComptimeRayonDemandInput"    comptime-rayon-demand-input    8 4)
                  ("ComptimeHtmlDemandInput"     comptime-html-demand-input    32 4)
                  ("ComptimeCmsDemandInput"      comptime-cms-demand-input     40 4)))
    (destructuring-bind (name sym sz align) spec
      (verify-struct-size! name `(:struct ,sym) sz align)))
  (dolist (spec '(("MandrillBudgetConfig" mandrill-budget-config process-bytes     0)
                  ("MandrillBudgetConfig" mandrill-budget-config event-ring-bytes 24)
                  ("MandrillBudgetConfig" mandrill-budget-config tokio-bytes      48)
                  ("MandrillBudgetConfig" mandrill-budget-config rayon-bytes      64)
                  ("MandrillEvent"        mandrill-event         kind              0)
                  ("MandrillEvent"        mandrill-event         op-id             8)
                  ("MandrillEvent"        mandrill-event         payload-ptr      40)
                  ("MandrillEvent"        mandrill-event         trace-id-hi      48)))
    (destructuring-bind (name sym slot off) spec
      (verify-slot-offset! name `(:struct ,sym) slot off)))
  t)

(eval-when (:load-toplevel :execute)
  (setf *post-runtime-open-hook* #'verify-runtime-abi!)
  (when (runtime-library-loaded-p)
    (verify-runtime-abi!)))
