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
