;;;; CFFI bindings for `crates/effect_sql` + `sqlx_turso` native MVCC engine
;;;; (`BEGIN CONCURRENT`, reversible `SqlMigrator`, savepoints, and zero-JSON SQL params/cells).

(in-package #:mandrill-ffi)

;; Pure-Lisp Typed SQL Parameter & Result Cell Structs ------------------------

(defstruct (sql-param (:constructor %make-sql-param (kind value)))
  (kind +mandrill-sql-param-null+ :type (unsigned-byte 32))
  (value nil))

(defun make-sql-param-null ()           (%make-sql-param +mandrill-sql-param-null+ nil))
(defun make-sql-param-int64 (value)     (%make-sql-param +mandrill-sql-param-int64+ value))
(defun make-sql-param-float64 (value)   (%make-sql-param +mandrill-sql-param-float64+ (float value 1.0d0)))
(defun make-sql-param-bool (value)      (%make-sql-param +mandrill-sql-param-bool+ (not (null value))))
(defun make-sql-param-text (value)      (%make-sql-param +mandrill-sql-param-text+ value))
(defun make-sql-param-blob (value)      (%make-sql-param +mandrill-sql-param-blob+ value))

(defstruct sql-cell
  (kind +mandrill-sql-param-null+ :type (unsigned-byte 32))
  (value nil))

;; Array Marshalling for `MandrillSqlParam` & `MandrillSqlMigrationSpec` ------

(defun normalize-sql-param (entry)
  (etypecase entry
    (sql-param entry)
    (list
     (ecase (first entry)
       (:null    (make-sql-param-null))
       (:int64   (make-sql-param-int64 (second entry)))
       (:float64 (make-sql-param-float64 (second entry)))
       (:bool    (make-sql-param-bool (second entry)))
       (:text    (make-sql-param-text (second entry)))
       (:blob    (make-sql-param-blob (second entry)))))))

(defun call-with-sql-params (params fn)
  (declare (type function fn))
  (let ((count (length params)))
    (if (zerop count)
        (funcall fn (cffi:null-pointer) 0)
        (let ((acquired nil))
          (unwind-protect
               (cffi:with-foreign-object (arr '(:struct mandrill-sql-param) count)
                 (let ((idx 0))
                   (map nil
                        (lambda (raw)
                          (let* ((param (normalize-sql-param raw))
                                 (kind (sql-param-kind param))
                                 (val (sql-param-value param))
                                 (p-ptr (cffi:mem-aptr arr '(:struct mandrill-sql-param) idx))
                                 (slice-ptr (cffi:foreign-slot-pointer p-ptr '(:struct mandrill-sql-param) 'bytes)))
                            (set-foreign-slots! p-ptr mandrill-sql-param
                              (kind kind)
                              (bool-val (if (= kind +mandrill-sql-param-bool+) (if val 1 0) 0))
                              (int-val (if (= kind +mandrill-sql-param-int64+) val 0))
                              (float-val (if (= kind +mandrill-sql-param-float64+) (float val 1.0d0) 0.0d0)))
                            (if (or (= kind +mandrill-sql-param-text+) (= kind +mandrill-sql-param-blob+))
                                (let ((buf (alloc-borrowed-slice! slice-ptr val)))
                                  (when buf (push buf acquired)))
                                (write-borrowed-slice! slice-ptr (cffi:null-pointer) 0))
                            (incf idx)))
                        params))
                 (funcall fn arr count))
            (dolist (buf acquired) (release-scratch-buffer buf)))))))

(defun call-with-sql-migrations (migrations fn)
  (declare (type function fn))
  (let ((count (length migrations)))
    (if (zerop count)
        (funcall fn (cffi:null-pointer) 0)
        (let ((acquired nil))
          (unwind-protect
               (cffi:with-foreign-object (arr '(:struct mandrill-sql-migration-spec) count)
                 (let ((idx 0))
                   (map nil
                        (lambda (raw)
                          (let* ((mig (normalize-migration-spec raw))
                                 (m-ptr (cffi:mem-aptr arr '(:struct mandrill-sql-migration-spec) idx)))
                            (set-foreign-slots! m-ptr mandrill-sql-migration-spec
                              (version (sql-migration-spec-version mig))
                              (reversible (if (sql-migration-spec-reversible mig) 1 0))
                              (pad 0))
                            (dolist (pair (list (cons 'description (sql-migration-spec-description mig))
                                                (cons 'up-sql (sql-migration-spec-up-sql mig))
                                                (cons 'down-sql (sql-migration-spec-down-sql mig))))
                              (let ((buf (alloc-borrowed-slice!
                                          (cffi:foreign-slot-pointer
                                           m-ptr '(:struct mandrill-sql-migration-spec) (car pair))
                                          (cdr pair))))
                                (when buf (push buf acquired))))
                            (incf idx)))
                        migrations))
                 (funcall fn arr count))
            (dolist (buf acquired) (release-scratch-buffer buf)))))))

;; Raw C-ABI Entrypoints (`c_api_data.rs`) ------------------------------------

(def-rt-cfun "mandrill_sql_pool_open" %sql-pool-open
  ((runtime :pointer) (url-ptr :pointer) (url-len mandrill-usize)
   (max-connections :uint32) (enable-mvcc :uint32) (out-pool-id :pointer)))

(def-rt-cfun "mandrill_sql_pool_close" %sql-pool-close ((runtime :pointer) (pool-id :uint64)))

(def-rt-cfun "mandrill_sql_migrate_up" %sql-migrate-up
  ((runtime :pointer) (pool-id :uint64) (migrations-ptr :pointer) (migration-count mandrill-usize)))

(def-rt-cfun "mandrill_sql_migrate_down" %sql-migrate-down
  ((runtime :pointer) (pool-id :uint64)
   (migrations-ptr :pointer) (migration-count mandrill-usize) (target-version :int64)))

(def-rt-cfun "mandrill_sql_migrate_up_async" %sql-migrate-up-async
  ((runtime :pointer) (pool-id :uint64)
   (migrations-ptr :pointer) (migration-count mandrill-usize) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_migrate_down_async" %sql-migrate-down-async
  ((runtime :pointer) (pool-id :uint64)
   (migrations-ptr :pointer) (migration-count mandrill-usize)
   (count mandrill-usize) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_migrate_plan_async" %sql-migrate-plan-async
  ((runtime :pointer) (pool-id :uint64)
   (migrations-ptr :pointer) (migration-count mandrill-usize) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_take_migration_plan" %sql-take-migration-plan
  ((runtime :pointer) (plan-id :uint64)
   (out-pending-count :pointer) (out-has-dirty :pointer) (out-dirty-version :pointer)))

(def-rt-cfun "mandrill_sql_migrate_recover_async" %sql-migrate-recover-async
  ((runtime :pointer) (pool-id :uint64)
   (migrations-ptr :pointer) (migration-count mandrill-usize) (step-applied :uint32) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_pool_exec_async" %sql-pool-exec-async
  ((runtime :pointer) (pool-id :uint64) (sql-ptr :pointer) (sql-len mandrill-usize)
   (params-ptr :pointer) (param-count mandrill-usize) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_pool_query_async" %sql-pool-query-async
  ((runtime :pointer) (pool-id :uint64) (sql-ptr :pointer) (sql-len mandrill-usize)
   (params-ptr :pointer) (param-count mandrill-usize) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_query_first_async" %sql-query-first-async
  ((runtime :pointer) (pool-id :uint64) (sql-ptr :pointer) (sql-len mandrill-usize)
   (params-ptr :pointer) (param-count mandrill-usize) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_query_scalar_async" %sql-query-scalar-async
  ((runtime :pointer) (pool-id :uint64) (sql-ptr :pointer) (sql-len mandrill-usize)
   (params-ptr :pointer) (param-count mandrill-usize) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_exec_batch_async" %sql-exec-batch-async
  ((runtime :pointer) (pool-id :uint64)
   (statements-ptr :pointer) (statement-count mandrill-usize)
   (params-ptr :pointer) (param-counts-ptr :pointer) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_exec_batch_atomic_async" %sql-exec-batch-atomic-async
  ((runtime :pointer) (pool-id :uint64)
   (statements-ptr :pointer) (statement-count mandrill-usize)
   (params-ptr :pointer) (param-counts-ptr :pointer) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_take_exec_summary" %sql-take-exec-summary
  ((runtime :pointer) (op-id :uint64)
   (out-rows-affected :pointer) (out-last-insert-rowid :pointer)))

(def-rt-cfun "mandrill_sql_tx_begin" %sql-tx-begin
  ((runtime :pointer) (pool-id :uint64) (tx-mode :uint32) (out-tx-id :pointer)))

(def-rt-cfun "mandrill_sql_tx_begin_async" %sql-tx-begin-async
  ((runtime :pointer) (pool-id :uint64) (tx-mode :uint32) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_tx_exec" %sql-tx-exec
  ((runtime :pointer) (tx-id :uint64) (sql-ptr :pointer) (sql-len mandrill-usize)
   (params-ptr :pointer) (param-count mandrill-usize) (out-rows-affected :pointer)))

(def-rt-cfun "mandrill_sql_tx_exec_async" %sql-tx-exec-async
  ((runtime :pointer) (tx-id :uint64) (sql-ptr :pointer) (sql-len mandrill-usize)
   (params-ptr :pointer) (param-count mandrill-usize) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_tx_query" %sql-tx-query
  ((runtime :pointer) (tx-id :uint64) (sql-ptr :pointer) (sql-len mandrill-usize)
   (params-ptr :pointer) (param-count mandrill-usize) (out-rowset-id :pointer)))

(def-rt-cfun "mandrill_sql_tx_query_async" %sql-tx-query-async
  ((runtime :pointer) (tx-id :uint64) (sql-ptr :pointer) (sql-len mandrill-usize)
   (params-ptr :pointer) (param-count mandrill-usize) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_rowset_dims" %sql-rowset-dims
  ((runtime :pointer) (rowset-id :uint64) (out-rows :pointer) (out-cols :pointer)))

(def-rt-cfun "mandrill_sql_rowset_col_name" %sql-rowset-col-name
  ((runtime :pointer) (rowset-id :uint64) (col-index :uint32)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_sql_rowset_cell" %sql-rowset-cell
  ((runtime :pointer) (rowset-id :uint64) (row-index :uint32) (col-index :uint32) (out-cell :pointer)))

(def-rt-cfun "mandrill_sql_rowset_release" %sql-rowset-release ((runtime :pointer) (rowset-id :uint64)))
(def-rt-cfun "mandrill_sql_tx_commit" %sql-tx-commit ((runtime :pointer) (tx-id :uint64)))
(def-rt-cfun "mandrill_sql_tx_commit_async" %sql-tx-commit-async ((runtime :pointer) (tx-id :uint64) (op-id :uint64)))
(def-rt-cfun "mandrill_sql_tx_rollback" %sql-tx-rollback ((runtime :pointer) (tx-id :uint64)))
(def-rt-cfun "mandrill_sql_tx_rollback_async" %sql-tx-rollback-async ((runtime :pointer) (tx-id :uint64) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_tx_savepoint_async" %sql-tx-savepoint-async
  ((runtime :pointer) (tx-id :uint64) (name-ptr :pointer) (name-len mandrill-usize) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_tx_release_savepoint_async" %sql-tx-release-savepoint-async
  ((runtime :pointer) (tx-id :uint64) (name-ptr :pointer) (name-len mandrill-usize) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_tx_rollback_to_savepoint_async" %sql-tx-rollback-to-savepoint-async
  ((runtime :pointer) (tx-id :uint64) (name-ptr :pointer) (name-len mandrill-usize) (op-id :uint64)))

;; Public High-Level Wrappers -------------------------------------------------

(defun sql-pool-open (runtime url max-connections &key (enable-mvcc t))
  (with-utf8-foreign-slice (u-ptr u-len url)
    (with-out-scalar (out-id :uint64)
      (%sql-pool-open runtime u-ptr u-len max-connections (if enable-mvcc 1 0) out-id))))

(defun sql-pool-close (runtime pool-id) (%sql-pool-close runtime pool-id))

(defun sql-migrate-up (runtime pool-id migrations)
  (call-with-sql-migrations migrations (lambda (ptr count) (%sql-migrate-up runtime pool-id ptr count))))

(defun sql-migrate-down (runtime pool-id migrations target-version)
  (call-with-sql-migrations migrations
    (lambda (ptr count) (%sql-migrate-down runtime pool-id ptr count target-version))))

(defun sql-migrate-up-async (runtime pool-id migrations op-id)
  "Submit non-blocking forward migration application (`SqlMigrator::up`) onto `EventRing`."
  (call-with-sql-migrations migrations
    (lambda (ptr count) (%sql-migrate-up-async runtime pool-id ptr count op-id))))

(defun sql-migrate-down-async (runtime pool-id migrations count op-id)
  "Submit non-blocking reverse migration rollback (`SqlMigrator::down` of COUNT steps) onto `EventRing`."
  (call-with-sql-migrations migrations
    (lambda (ptr mig-count) (%sql-migrate-down-async runtime pool-id ptr mig-count count op-id))))

(defun sql-migrate-plan-async (runtime pool-id migrations op-id)
  (call-with-sql-migrations migrations
    (lambda (ptr count) (%sql-migrate-plan-async runtime pool-id ptr count op-id))))

(defun sql-take-migration-plan (runtime plan-id)
  "Take and remove a retained migration plan snapshot for PLAN-ID.
Returns `(values status pending-count has-dirty-p dirty-version)`."
  (cffi:with-foreign-objects ((out-pending 'mandrill-usize)
                              (out-dirty-p :uint32)
                              (out-dirty-ver :int64))
    (setf (cffi:mem-ref out-pending 'mandrill-usize) 0
          (cffi:mem-ref out-dirty-p :uint32) 0
          (cffi:mem-ref out-dirty-ver :int64) 0)
    (let ((status (%sql-take-migration-plan runtime plan-id out-pending out-dirty-p out-dirty-ver)))
      (if (= status +mandrill-status-ok+)
          (values status
                  (cffi:mem-ref out-pending 'mandrill-usize)
                  (not (zerop (cffi:mem-ref out-dirty-p :uint32)))
                  (cffi:mem-ref out-dirty-ver :int64))
          (values status 0 nil 0)))))

(defun sql-migrate-recover-async (runtime pool-id migrations step-applied-p op-id)
  (call-with-sql-migrations migrations
    (lambda (ptr count) (%sql-migrate-recover-async runtime pool-id ptr count (if step-applied-p 1 0) op-id))))

(defun sql-pool-exec-async (runtime pool-id sql-text op-id &key params)
  "Submit a non-blocking async SQL DML/DDL statement directly on POOL-ID onto `EventRing`."
  (with-utf8-foreign-slice (s-ptr s-len sql-text)
    (call-with-sql-params params
      (lambda (p-ptr p-count) (%sql-pool-exec-async runtime pool-id s-ptr s-len p-ptr p-count op-id)))))

(defun sql-pool-query-async (runtime pool-id sql-text op-id &key params)
  "Submit a non-blocking async SQL query directly on POOL-ID onto `EventRing`."
  (with-utf8-foreign-slice (s-ptr s-len sql-text)
    (call-with-sql-params params
      (lambda (p-ptr p-count) (%sql-pool-query-async runtime pool-id s-ptr s-len p-ptr p-count op-id)))))

(defun %call-with-sql-batch-args (statements params-list fn)
  (declare (type function fn))
  (with-borrowed-slices (s-ptr s-count statements)
    (if (null params-list)
        (funcall fn s-ptr s-count (cffi:null-pointer) (cffi:null-pointer))
        (let* ((param-groups (coerce params-list 'list))
               (counts (mapcar #'length param-groups))
               (expected-total (reduce #'+ counts :initial-value 0))
               (flat-params (apply #'append (mapcar (lambda (g) (coerce g 'list)) param-groups))))
          (if (/= (length counts) s-count)
              +mandrill-status-invalid-arg+
              (call-with-sql-params flat-params
                (lambda (p-ptr p-count)
                  (cond
                    ((/= p-count expected-total) +mandrill-status-invalid-arg+)
                    ((zerop s-count)
                     (funcall fn s-ptr 0 p-ptr (cffi:null-pointer)))
                    (t
                     (cffi:with-foreign-object (c-arr 'mandrill-usize s-count)
                       (loop for cnt in counts
                             for idx from 0
                             do (setf (cffi:mem-aref c-arr 'mandrill-usize idx) cnt))
                       (funcall fn s-ptr s-count p-ptr c-arr)))))))))))

(defun sql-query-first-async (runtime pool-id sql-text op-id &key params)
  "Submit a non-blocking single-row optional query (`SqlClient::first`) directly on POOL-ID onto `EventRing`."
  (with-utf8-foreign-slice (s-ptr s-len sql-text)
    (call-with-sql-params params
      (lambda (p-ptr p-count)
        (%sql-query-first-async runtime pool-id s-ptr s-len p-ptr p-count op-id)))))

(defun sql-query-scalar-async (runtime pool-id sql-text op-id &key params)
  "Submit a non-blocking required ordinal-0 scalar query (`SqlClient::scalar`) directly on POOL-ID onto `EventRing`."
  (with-utf8-foreign-slice (s-ptr s-len sql-text)
    (call-with-sql-params params
      (lambda (p-ptr p-count)
        (%sql-query-scalar-async runtime pool-id s-ptr s-len p-ptr p-count op-id)))))

(defun sql-exec-batch-async (runtime pool-id statements op-id &key params-list)
  "Submit a non-blocking ordered batch of SQL statements (`SqlClient::batch`) on POOL-ID onto `EventRing`."
  (%call-with-sql-batch-args statements params-list
    (lambda (s-ptr s-count p-ptr c-ptr)
      (%sql-exec-batch-async runtime pool-id s-ptr s-count p-ptr c-ptr op-id))))

(defun sql-exec-batch-atomic-async (runtime pool-id statements op-id &key params-list)
  "Submit a non-blocking atomic prepared SQL batch (`PreparedSqlBatchPool` + `PreparedSqlRowsPool`) on POOL-ID onto `EventRing`."
  (%call-with-sql-batch-args statements params-list
    (lambda (s-ptr s-count p-ptr c-ptr)
      (%sql-exec-batch-atomic-async runtime pool-id s-ptr s-count p-ptr c-ptr op-id))))

(defun sql-take-exec-summary (runtime op-id)
  "Take and remove the retained execution summary for OP-ID.
Returns `(values status rows-affected last-insert-rowid)`."
  (cffi:with-foreign-objects ((out-rows :uint64) (out-rowid :int64))
    (setf (cffi:mem-ref out-rows :uint64) 0
          (cffi:mem-ref out-rowid :int64) 0)
    (let ((status (%sql-take-exec-summary runtime op-id out-rows out-rowid)))
      (if (= status +mandrill-status-ok+)
          (values status
                  (cffi:mem-ref out-rows :uint64)
                  (cffi:mem-ref out-rowid :int64))
          (values status 0 0)))))

(defun sql-tx-begin (runtime pool-id &key (tx-mode +mandrill-sql-tx-concurrent+))
  (with-out-scalar (out-id :uint64) (%sql-tx-begin runtime pool-id tx-mode out-id)))

(defun sql-tx-begin-async (runtime pool-id op-id &key (tx-mode +mandrill-sql-tx-concurrent+))
  (%sql-tx-begin-async runtime pool-id tx-mode op-id))

(defun sql-tx-exec (runtime tx-id sql-text &key params)
  (with-utf8-foreign-slice (s-ptr s-len sql-text)
    (call-with-sql-params params
      (lambda (p-ptr p-count)
        (with-out-scalar (out-affected :uint64)
          (%sql-tx-exec runtime tx-id s-ptr s-len p-ptr p-count out-affected))))))

(defun sql-tx-exec-async (runtime tx-id sql-text op-id &key params)
  (with-utf8-foreign-slice (s-ptr s-len sql-text)
    (call-with-sql-params params
      (lambda (p-ptr p-count) (%sql-tx-exec-async runtime tx-id s-ptr s-len p-ptr p-count op-id)))))

(defun sql-tx-query (runtime tx-id sql-text &key params)
  (with-utf8-foreign-slice (s-ptr s-len sql-text)
    (call-with-sql-params params
      (lambda (p-ptr p-count)
        (with-out-scalar (out-rs-id :uint64)
          (%sql-tx-query runtime tx-id s-ptr s-len p-ptr p-count out-rs-id))))))

(defun sql-tx-query-async (runtime tx-id sql-text op-id &key params)
  (with-utf8-foreign-slice (s-ptr s-len sql-text)
    (call-with-sql-params params
      (lambda (p-ptr p-count) (%sql-tx-query-async runtime tx-id s-ptr s-len p-ptr p-count op-id)))))

(defun sql-rowset-dims (runtime rowset-id)
  (cffi:with-foreign-objects ((out-rows :uint32) (out-cols :uint32))
    (setf (cffi:mem-ref out-rows :uint32) 0 (cffi:mem-ref out-cols :uint32) 0)
    (let ((status (%sql-rowset-dims runtime rowset-id out-rows out-cols)))
      (if (= status +mandrill-status-ok+)
          (values status (cffi:mem-ref out-rows :uint32) (cffi:mem-ref out-cols :uint32))
          (values status 0 0)))))

(defun sql-rowset-col-name (runtime rowset-id col-index &key (capacity 0))
  "Copy column name at COL-INDEX for open ROWSET-ID with two-phase sizing.
Returns `(values status col-name-or-nil)`."
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%sql-rowset-col-name runtime rowset-id col-index out-ptr out-cap out-len))))

(defun sql-rowset-cell (runtime rowset-id row-index col-index)
  (cffi:with-foreign-object (cell-ptr '(:struct mandrill-sql-cell))
    (let ((status (%sql-rowset-cell runtime rowset-id row-index col-index cell-ptr)))
      (if (= status +mandrill-status-ok+)
          (cffi:with-foreign-slots ((kind bool-val int-val float-val) cell-ptr (:struct mandrill-sql-cell))
            (let ((cell-val
                    (cond
                      ((= kind +mandrill-sql-param-null+)    nil)
                      ((= kind +mandrill-sql-param-int64+)   int-val)
                      ((= kind +mandrill-sql-param-float64+) float-val)
                      ((= kind +mandrill-sql-param-bool+)    (not (zerop bool-val)))
                      ((= kind +mandrill-sql-param-text+)    (read-foreign-slot-string cell-ptr 'mandrill-sql-cell 'bytes))
                      ((= kind +mandrill-sql-param-blob+)    (read-foreign-slot-octets cell-ptr 'mandrill-sql-cell 'bytes))
                      (t nil))))
              (values status (make-sql-cell :kind kind :value cell-val))))
          (values status nil)))))

(defun sql-rowset-release (runtime rowset-id)     (%sql-rowset-release runtime rowset-id))
(defun sql-tx-commit (runtime tx-id)              (%sql-tx-commit runtime tx-id))
(defun sql-tx-commit-async (runtime tx-id op-id)  (%sql-tx-commit-async runtime tx-id op-id))
(defun sql-tx-rollback (runtime tx-id)            (%sql-tx-rollback runtime tx-id))
(defun sql-tx-rollback-async (runtime tx-id op-id) (%sql-tx-rollback-async runtime tx-id op-id))

(defun sql-tx-savepoint-async (runtime tx-id name op-id)
  (with-utf8-foreign-slice (n-ptr n-len name) (%sql-tx-savepoint-async runtime tx-id n-ptr n-len op-id)))

(defun sql-tx-release-savepoint-async (runtime tx-id name op-id)
  (with-utf8-foreign-slice (n-ptr n-len name) (%sql-tx-release-savepoint-async runtime tx-id n-ptr n-len op-id)))

(defun sql-tx-rollback-to-savepoint-async (runtime tx-id name op-id)
  (with-utf8-foreign-slice (n-ptr n-len name) (%sql-tx-rollback-to-savepoint-async runtime tx-id n-ptr n-len op-id)))

;; Phase R13 Full `crates/effect_sql` Config, Cursor, Migrator v2, Telemetry, & Verification

(defstruct sql-pool-open-config
  (url "" :type string)
  (vfs "" :type string)
  (encryption-cipher "" :type string)
  (encryption-hexkey "" :type string)
  (sync-remote-url "" :type string)
  (sync-auth-token "" :type string)
  (sync-client-name "" :type string)
  (pragmas nil :type list)
  (busy-timeout-ms 5000 :type (unsigned-byte 64))
  (acquire-timeout-ms 0 :type (unsigned-byte 64))
  (idle-timeout-ms 0 :type (unsigned-byte 64))
  (max-lifetime-ms 0 :type (unsigned-byte 64))
  (sync-long-poll-timeout-ms 0 :type (unsigned-byte 64))
  (max-connections 4 :type (unsigned-byte 32))
  (min-connections 0 :type (unsigned-byte 32))
  (flags (logior +mandrill-sql-flag-create-if-missing+ +mandrill-sql-flag-foreign-keys+) :type (unsigned-byte 32))
  (experimental-features-mask 0 :type (unsigned-byte 32))
  (statement-cache-capacity 100 :type (unsigned-byte 32))
  (sync-flags 0 :type (unsigned-byte 32))
  (prepared-sessions 0 :type (unsigned-byte 32))
  (prepared-row-lanes 0 :type (unsigned-byte 32))
  (prepared-rows-per-lane 0 :type (unsigned-byte 32))
  (max-rows-limit 0 :type (unsigned-byte 32)))

(defstruct sql-dirty-migration-info
  (has-dirty nil :type boolean)
  (direction +mandrill-sql-mig-dir-up+ :type (unsigned-byte 32))
  (version 0 :type integer)
  (name "" :type string)
  (checksum "" :type string))

(defstruct sql-observation-snapshot
  (completed 0 :type (unsigned-byte 64))
  (succeeded 0 :type (unsigned-byte 64))
  (failed 0 :type (unsigned-byte 64))
  (defected 0 :type (unsigned-byte 64))
  (interrupted 0 :type (unsigned-byte 64))
  (cleanup-failed 0 :type (unsigned-byte 64))
  (diagnostics-recorded 0 :type (unsigned-byte 64))
  (last-duration-ns 0 :type (unsigned-byte 64))
  (last-result-count 0 :type (unsigned-byte 64))
  (has-last-result-count nil :type boolean)
  (last-operation 0 :type (unsigned-byte 32))
  (op-counts (make-array 9 :element-type '(unsigned-byte 64) :initial-element 0)))

(defstruct sql-verification-query-spec
  (name "" :type string)
  (sql "" :type string)
  (check-expected-params nil :type boolean)
  (expected-params 0 :type (unsigned-byte 32)))

(defstruct sql-verification-report
  (migrations-applied 0 :type (unsigned-byte 64))
  (queries-verified 0 :type (unsigned-byte 64))
  (reversibility-verified nil :type boolean))

(defun call-with-sql-migrations-v2 (migrations fn)
  (declare (type function fn))
  (let ((count (length migrations)))
    (if (zerop count)
        (funcall fn (cffi:null-pointer) 0)
        (let ((acquired nil))
          (unwind-protect
               (cffi:with-foreign-object (arr '(:struct mandrill-sql-migration-spec-v2) count)
                 (let ((idx 0))
                   (map nil
                        (lambda (raw)
                          (let* ((mig (normalize-migration-spec raw))
                                 (m-ptr (cffi:mem-aptr arr '(:struct mandrill-sql-migration-spec-v2) idx)))
                            (set-foreign-slots! m-ptr mandrill-sql-migration-spec-v2
                              (version (sql-migration-spec-version mig))
                              (reversible (if (sql-migration-spec-reversible mig) 1 0))
                              (no-tx (if (sql-migration-spec-no-tx mig) 1 0)))
                            (dolist (pair (list (cons 'description (sql-migration-spec-description mig))
                                                (cons 'up-sql (sql-migration-spec-up-sql mig))
                                                (cons 'down-sql (sql-migration-spec-down-sql mig))))
                              (let ((buf (alloc-borrowed-slice!
                                          (cffi:foreign-slot-pointer
                                           m-ptr '(:struct mandrill-sql-migration-spec-v2) (car pair))
                                          (cdr pair))))
                                (when buf (push buf acquired))))
                            (incf idx)))
                        migrations))
                 (funcall fn arr count))
            (dolist (buf acquired) (release-scratch-buffer buf)))))))

(defun call-with-sql-verification-queries (queries fn)
  (declare (type function fn))
  (let ((count (length queries)))
    (if (zerop count)
        (funcall fn (cffi:null-pointer) 0)
        (let ((acquired nil))
          (unwind-protect
               (cffi:with-foreign-object (arr '(:struct mandrill-sql-verification-query-spec) count)
                 (let ((idx 0))
                   (map nil
                        (lambda (q)
                          (let ((q-ptr (cffi:mem-aptr arr '(:struct mandrill-sql-verification-query-spec) idx)))
                            (set-foreign-slots! q-ptr mandrill-sql-verification-query-spec
                              (check-expected-params (if (sql-verification-query-spec-check-expected-params q) 1 0))
                              (expected-params (sql-verification-query-spec-expected-params q)))
                            (dolist (pair (list (cons 'name (sql-verification-query-spec-name q))
                                                (cons 'sql (sql-verification-query-spec-sql q))))
                              (let ((buf (alloc-borrowed-slice!
                                          (cffi:foreign-slot-pointer
                                           q-ptr '(:struct mandrill-sql-verification-query-spec) (car pair))
                                          (cdr pair))))
                                (when buf (push buf acquired))))
                            (incf idx)))
                        queries))
                 (funcall fn arr count))
            (dolist (buf acquired) (release-scratch-buffer buf)))))))

(defun %call-with-sql-migrate-request (pool-id journal migrations count allow-maintenance-p step-applied-p fn)
  (declare (type function fn))
  (with-utf8-foreign-slice (j-ptr j-len (or journal ""))
    (call-with-sql-migrations-v2 migrations
      (lambda (m-ptr m-count)
        (cffi:with-foreign-object (req '(:struct mandrill-sql-migrate-request))
          (set-foreign-slots! req mandrill-sql-migrate-request
            (pool-id pool-id)
            (:slice journal j-ptr j-len)
            (migrations-ptr m-ptr)
            (migration-count m-count)
            (count count)
            (allow-maintenance (if allow-maintenance-p 1 0))
            (step-applied (if step-applied-p 1 0)))
          (funcall fn req))))))

;; 11 New R13 C-ABI Entrypoints (`c_api_sql.rs`) ------------------------------

(def-rt-cfun "mandrill_sql_pool_open_with_config" %sql-pool-open-with-config
  ((runtime :pointer) (config-ptr :pointer) (out-pool-id :pointer)))

(def-rt-cfun "mandrill_sql_migrate_up_v2_async" %sql-migrate-up-v2-async
  ((runtime :pointer) (req-ptr :pointer) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_migrate_down_v2_async" %sql-migrate-down-v2-async
  ((runtime :pointer) (req-ptr :pointer) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_migrate_plan_v2_async" %sql-migrate-plan-v2-async
  ((runtime :pointer) (req-ptr :pointer) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_migrate_recover_v2_async" %sql-migrate-recover-v2-async
  ((runtime :pointer) (req-ptr :pointer) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_take_migration_plan_detail" %sql-take-migration-plan-detail
  ((runtime :pointer) (plan-id :uint64)
   (out-pending-count :pointer) (out-dirty-info :pointer)
   (out-down-versions-ptr :pointer) (out-down-versions-cap mandrill-usize)
   (out-down-versions-len :pointer)))

(def-rt-cfun "mandrill_sql_cursor_open_async" %sql-cursor-open-async
  ((runtime :pointer) (spec-ptr :pointer) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_cursor_next_async" %sql-cursor-next-async
  ((runtime :pointer) (cursor-id :uint64) (op-id :uint64)))

(def-rt-cfun "mandrill_sql_cursor_close" %sql-cursor-close
  ((runtime :pointer) (cursor-id :uint64)))

(def-rt-cfun "mandrill_sql_telemetry_snapshot" %sql-telemetry-snapshot
  ((runtime :pointer) (out-snapshot :pointer)))

(def-rt-cfun "mandrill_sql_verify_catalog" %sql-verify-catalog
  ((runtime :pointer) (req-ptr :pointer) (out-report :pointer)))

;; High-Level Phase R13 Wrappers ----------------------------------------------

(defun sql-pool-open-with-config (runtime config)
  "Open a Turso SQL pool using a full `sql-pool-open-config`.
Returns `(values status pool-id-or-nil)`."
  (with-foreign-slices ((u-p u-l (sql-pool-open-config-url config))
                        (v-p v-l (sql-pool-open-config-vfs config))
                        (ec-p ec-l (sql-pool-open-config-encryption-cipher config))
                        (eh-p eh-l (sql-pool-open-config-encryption-hexkey config))
                        (sr-p sr-l (sql-pool-open-config-sync-remote-url config))
                        (sa-p sa-l (sql-pool-open-config-sync-auth-token config))
                        (sc-p sc-l (sql-pool-open-config-sync-client-name config)))
    (with-header-pairs (pr-ptr pr-len (sql-pool-open-config-pragmas config))
      (cffi:with-foreign-object (raw '(:struct mandrill-sql-pool-open-config))
        (set-foreign-slots! raw mandrill-sql-pool-open-config
          (:slice url u-p u-l)
          (:slice vfs v-p v-l)
          (:slice encryption-cipher ec-p ec-l)
          (:slice encryption-hexkey eh-p eh-l)
          (:slice sync-remote-url sr-p sr-l)
          (:slice sync-auth-token sa-p sa-l)
          (:slice sync-client-name sc-p sc-l)
          (pragmas-ptr pr-ptr)
          (pragmas-len pr-len)
          (busy-timeout-ms (sql-pool-open-config-busy-timeout-ms config))
          (acquire-timeout-ms (sql-pool-open-config-acquire-timeout-ms config))
          (idle-timeout-ms (sql-pool-open-config-idle-timeout-ms config))
          (max-lifetime-ms (sql-pool-open-config-max-lifetime-ms config))
          (sync-long-poll-timeout-ms (sql-pool-open-config-sync-long-poll-timeout-ms config))
          (max-connections (sql-pool-open-config-max-connections config))
          (min-connections (sql-pool-open-config-min-connections config))
          (flags (sql-pool-open-config-flags config))
          (experimental-features-mask (sql-pool-open-config-experimental-features-mask config))
          (statement-cache-capacity (sql-pool-open-config-statement-cache-capacity config))
          (sync-flags (sql-pool-open-config-sync-flags config))
          (prepared-sessions (sql-pool-open-config-prepared-sessions config))
          (prepared-row-lanes (sql-pool-open-config-prepared-row-lanes config))
          (prepared-rows-per-lane (sql-pool-open-config-prepared-rows-per-lane config))
          (max-rows-limit (sql-pool-open-config-max-rows-limit config)))
        (with-out-scalar (out-id :uint64)
          (%sql-pool-open-with-config runtime raw out-id))))))

(defun sql-migrate-up-v2-async (runtime pool-id journal migrations op-id &key allow-maintenance)
  "Submit a v2 forward migration request (custom journal, `no-tx`, maintenance guard) onto `EventRing`."
  (%call-with-sql-migrate-request pool-id journal migrations 0 allow-maintenance nil
    (lambda (req) (%sql-migrate-up-v2-async runtime req op-id))))

(defun sql-migrate-down-v2-async (runtime pool-id journal migrations count op-id &key allow-maintenance)
  "Submit a v2 rollback migration request of COUNT steps onto `EventRing`."
  (%call-with-sql-migrate-request pool-id journal migrations count allow-maintenance nil
    (lambda (req) (%sql-migrate-down-v2-async runtime req op-id))))

(defun sql-migrate-plan-v2-async (runtime pool-id journal migrations op-id &key (down-steps 0))
  "Submit a v2 migration plan inspection request onto `EventRing` (`down-steps` sets `DownPlan` step count)."
  (%call-with-sql-migrate-request pool-id journal migrations down-steps nil nil
    (lambda (req) (%sql-migrate-plan-v2-async runtime req op-id))))

(defun sql-migrate-recover-v2-async (runtime pool-id journal migrations step-applied-p op-id &key allow-maintenance)
  "Submit a v2 dirty migration recovery request onto `EventRing`."
  (%call-with-sql-migrate-request pool-id journal migrations 0 allow-maintenance step-applied-p
    (lambda (req) (%sql-migrate-recover-v2-async runtime req op-id))))

(defun %unpack-dirty-migration-info (raw)
  (cffi:with-foreign-slots ((has-dirty direction version name-len checksum-len)
                            raw (:struct mandrill-sql-dirty-migration-info))
    (let* ((name-ptr (cffi:foreign-slot-pointer raw '(:struct mandrill-sql-dirty-migration-info) 'name))
           (ck-ptr (cffi:foreign-slot-pointer raw '(:struct mandrill-sql-dirty-migration-info) 'checksum))
           (safe-name-len (min name-len 256))
           (safe-ck-len (min checksum-len 64)))
      (make-sql-dirty-migration-info
       :has-dirty (not (zerop has-dirty))
       :direction direction
       :version version
       :name (read-foreign-utf8-string name-ptr safe-name-len)
       :checksum (read-foreign-utf8-string ck-ptr safe-ck-len)))))

(defun sql-take-migration-plan-detail (runtime plan-id &key (down-versions-capacity 0))
  "Take and remove a detailed migration plan snapshot for PLAN-ID using two-phase sizing.
Returns `(values status pending-count dirty-info down-versions-list)`."
  (let ((cap (or down-versions-capacity 0))
        (retries-left 2))
    (cffi:with-foreign-objects ((out-pending 'mandrill-usize)
                                (out-dirty '(:struct mandrill-sql-dirty-migration-info))
                                (out-len 'mandrill-usize))
      (loop
        (setf (cffi:mem-ref out-pending 'mandrill-usize) 0
              (cffi:mem-ref out-len 'mandrill-usize) 0)
        (let ((status 0)
              (needed 0)
              (pending 0)
              (dirty-info nil)
              (versions nil))
          (if (zerop cap)
              (progn
                (setf status (%sql-take-migration-plan-detail
                              runtime plan-id out-pending out-dirty
                              (cffi:null-pointer) 0 out-len)
                      needed (cffi:mem-ref out-len 'mandrill-usize))
                (when (= status +mandrill-status-ok+)
                  (setf pending (cffi:mem-ref out-pending 'mandrill-usize)
                        dirty-info (%unpack-dirty-migration-info out-dirty)
                        versions nil)))
              (cffi:with-foreign-object (ver-arr :int64 cap)
                (setf status (%sql-take-migration-plan-detail
                              runtime plan-id out-pending out-dirty
                              ver-arr cap out-len)
                      needed (cffi:mem-ref out-len 'mandrill-usize))
                (when (= status +mandrill-status-ok+)
                  (setf pending (cffi:mem-ref out-pending 'mandrill-usize)
                        dirty-info (%unpack-dirty-migration-info out-dirty)
                        versions (loop for i below needed
                                       collect (cffi:mem-aref ver-arr :int64 i))))))
          (cond
            ((= status +mandrill-status-ok+)
             (return (values status pending dirty-info versions)))
            ((and (plusp retries-left)
                  (= status +mandrill-status-memory-underbudget+)
                  (> needed cap))
             (decf retries-left)
             (setf cap needed))
            (t
             (return (values status 0 nil nil)))))))))

(defun sql-cursor-open-async (runtime pool-id tx-id sql-text op-id &key params (max-rows 0))
  "Submit a non-blocking streaming `NativeCursor` open onto `EventRing` (`flags = 5`).
Pass `tx-id = 0` for a pool-level cursor."
  (with-utf8-foreign-slice (s-ptr s-len sql-text)
    (call-with-sql-params params
      (lambda (p-ptr p-count)
        (cffi:with-foreign-object (spec '(:struct mandrill-sql-cursor-open-spec))
          (set-foreign-slots! spec mandrill-sql-cursor-open-spec
            (pool-id pool-id)
            (tx-id tx-id)
            (:slice sql s-ptr s-len)
            (params-ptr p-ptr)
            (param-count p-count)
            (max-rows max-rows))
          (%sql-cursor-open-async runtime spec op-id))))))

(defun sql-cursor-next-async (runtime cursor-id op-id)
  "Advance an open `NativeCursor` by one row onto `EventRing`."
  (%sql-cursor-next-async runtime cursor-id op-id))

(defun sql-cursor-close (runtime cursor-id)
  "Close and release an open `NativeCursor`."
  (%sql-cursor-close runtime cursor-id))

(defun sql-telemetry-snapshot (runtime)
  "Snapshot redacted `SqlObservation` telemetry counters.
Returns `(values status sql-observation-snapshot-or-nil)`."
  (cffi:with-foreign-object (raw '(:struct mandrill-sql-observation-snapshot))
    (let ((st (%sql-telemetry-snapshot runtime raw)))
      (if (= st +mandrill-status-ok+)
          (cffi:with-foreign-slots ((completed succeeded failed defected interrupted
                                     cleanup-failed diagnostics-recorded
                                     last-duration-ns last-result-count
                                     has-last-result-count last-operation)
                                    raw (:struct mandrill-sql-observation-snapshot))
            (let ((op-arr (make-array 9 :element-type '(unsigned-byte 64) :initial-element 0))
                  (op-ptr (cffi:foreign-slot-pointer raw '(:struct mandrill-sql-observation-snapshot) 'op-counts)))
              (dotimes (i 9)
                (setf (aref op-arr i) (cffi:mem-aref op-ptr :uint64 i)))
              (values st
                      (make-sql-observation-snapshot
                       :completed completed
                       :succeeded succeeded
                       :failed failed
                       :defected defected
                       :interrupted interrupted
                       :cleanup-failed cleanup-failed
                       :diagnostics-recorded diagnostics-recorded
                       :last-duration-ns last-duration-ns
                       :last-result-count last-result-count
                       :has-last-result-count (not (zerop has-last-result-count))
                       :last-operation last-operation
                       :op-counts op-arr))))
          (values st nil)))))

(defun sql-verify-catalog (runtime journal migrations queries &key (verify-reversibility t))
  "Verify a migration catalog and optional query list against an isolated in-memory Turso database.
Returns `(values status sql-verification-report-or-nil)`."
  (with-utf8-foreign-slice (j-ptr j-len (or journal ""))
    (call-with-sql-migrations-v2 migrations
      (lambda (m-ptr m-count)
        (call-with-sql-verification-queries queries
          (lambda (q-ptr q-count)
            (cffi:with-foreign-objects ((req '(:struct mandrill-sql-verify-catalog-request))
                                        (rep '(:struct mandrill-sql-verification-report)))
              (set-foreign-slots! req mandrill-sql-verify-catalog-request
                (:slice journal j-ptr j-len)
                (migrations-ptr m-ptr)
                (migration-count m-count)
                (queries-ptr q-ptr)
                (query-count q-count)
                (verify-reversibility (if verify-reversibility 1 0))
                (pad 0))
              (let ((st (%sql-verify-catalog runtime req rep)))
                (if (= st +mandrill-status-ok+)
                    (cffi:with-foreign-slots ((migrations-applied queries-verified reversibility-verified)
                                              rep (:struct mandrill-sql-verification-report))
                      (values st
                              (make-sql-verification-report
                               :migrations-applied migrations-applied
                               :queries-verified queries-verified
                               :reversibility-verified (not (zerop reversibility-verified)))))
                    (values st nil))))))))))
