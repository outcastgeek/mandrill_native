;;;; cl/effect_tokio/blocking.lisp
;;;;
;;;; Bounded `TokioBlocking` file I/O offload over `mandrill-ffi` + `EventRing`,
;;;; releasing pinned Rust payload handles uninterruptibly on all 5 `Exit` channels.

(in-package #:effect-tokio)

;; Bounded file read spec & outcome --------------------------------------------

(eff:def-record BlockingFileRead (:prefix blocking-file-read)
  (path String)
  (max-bytes UFix))

(eff:def-record BlockingReadOutcome (:prefix blocking-read)
  (bytes eff:Octets)
  (length U32)
  (resource-id U64))

(coalton-toplevel

  (declare blocking-file-read (String * UFix -> (Result eff:RuntimeError BlockingFileRead)))
  (define (blocking-file-read path max-bytes)
    "Construct a validated `BlockingFileRead` spec (non-empty `path`, `max-bytes` >= 1)."
    (cond
      ((eff:str-empty? path) (Err (eff:RtInvalidArg "blocking-file-read: path must not be empty")))
      ((== max-bytes 0)      (Err (eff:RtInvalidArg "blocking-file-read: max-bytes must be >= 1")))
      (True                  (Ok (BlockingFileRead path max-bytes)))))

  ;; Offload operations --------------------------------------------------------

  (define (%release-blocking-event-payload rt-handle ev)
    (eff:eff-catch-all
     (eff:async-event-release-payload rt-handle ev)
     (fn (err)
       (match err
         ((eff:RtNotFound _) (eff:eff-unit))
         (_                  (eff:eff-fail err))))))

  (declare blocking-read-file-outcome (eff:HasBlocking :r => BlockingFileRead -> (eff:Effect :r eff:RuntimeError BlockingReadOutcome)))
  (define (blocking-read-file-outcome spec)
    (let ((path (.path spec))
          (max-bytes (.max-bytes spec)))
      (do
        (eff:require-non-empty path (eff:RtInvalidArg "blocking-read-file: path must not be empty"))
        (eff:require (> max-bytes 0) (eff:RtInvalidArg "blocking-read-file: max-bytes must be >= 1"))
        (rt-handle <- (eff:eff-asks eff:blocking-handle))
        (eff:eff-bracket
         (eff:eff-interruptible
          (eff:await-runtime-op
           (fn (e op-id)
             (let ((rt (eff:runtime-handle-raw (eff:blocking-handle e))))
               (lisp (-> I32) (rt op-id path max-bytes)
                 (ffi:tokio-submit-blocking-file-read rt op-id path max-bytes))))))
         (fn (ev _) (%release-blocking-event-payload rt-handle ev))
         (fn (ev)
           (let ((st (eff:async-event-status ev)))
             (if (== st 0)
                 (eff:eff-succeed
                  (BlockingReadOutcome (eff:async-event-read-octets ev)
                                       (eff:async-event-payload-len ev)
                                       (eff:async-event-resource-id ev)))
                 (eff:eff-fail (eff:runtime-error-from-status
                                st "tokio-submit-blocking-file-read")))))))))

  (declare blocking-read-file-bytes (eff:HasBlocking :r => String * UFix -> (eff:Effect :r eff:RuntimeError eff:Octets)))
  (define (blocking-read-file-bytes path max-bytes)
    (do
      (spec <- (eff:eff-from-result (blocking-file-read path max-bytes)))
      (eff:eff-map blocking-read-bytes (blocking-read-file-outcome spec))))

  (declare blocking-read-file-utf8 (eff:HasBlocking :r => String * UFix -> (eff:Effect :r eff:RuntimeError String)))
  (define (blocking-read-file-utf8 path max-bytes)
    (do
      (octets <- (blocking-read-file-bytes path max-bytes))
      (eff:eff-map-error eff:RtProtocolError (eff:eff-from-result (eff:octets->string octets))))))

;; `TokioTasks` & `TokioBlocking` Active Counters, Atomic Write, & Metadata ---

(eff:def-ffi-effect tokio-tasks-active (-> :ufix)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "tokio-tasks-active"
  :lisp (ffi:tokio-tasks-active rt-raw))

(eff:def-ffi-effect tokio-blocking-active (-> :ufix)
  :cap eff:HasBlocking :handle eff:blocking-handle
  :err eff:RuntimeError :err-fn eff:runtime-error-from-status :ctx "tokio-blocking-active"
  :lisp (ffi:tokio-blocking-active rt-raw))

(eff:def-record FileMetadata (:prefix file-metadata)
  (:size        :u64)
  (:is-file?    :bool)
  (:is-dir?     :bool)
  (:readonly?   :bool)
  (:modified-ms :i64))

(cl:defun %parse-file-metadata-tsv (raw mk-fn)
  "Parse Rust TSV metadata (`size=..	is_file=..	is_dir=..	readonly=..	modified_ms=..`)."
  (cl:let ((size cl:nil) (is-file cl:nil) (is-dir cl:nil) (readonly cl:nil) (mod-ms cl:nil)
           (len (cl:length raw))
           (pos 0))
    (cl:loop :while (cl:< pos len) :do
      (cl:let* ((tab (cl:or (cl:position #\Tab raw :start pos) len))
                (eqp (cl:position #\= raw :start pos :end tab)))
        (cl:when eqp
          (cl:let ((k (cl:subseq raw pos eqp))
                   (v (cl:ignore-errors (cl:parse-integer raw :start (cl:1+ eqp) :end tab))))
            (cl:when v
              (cl:cond
                ((cl:string= k "size")        (cl:setf size v))
                ((cl:string= k "is_file")     (cl:setf is-file (cl:not (cl:zerop v))))
                ((cl:string= k "is_dir")      (cl:setf is-dir (cl:not (cl:zerop v))))
                ((cl:string= k "readonly")    (cl:setf readonly (cl:not (cl:zerop v))))
                ((cl:string= k "modified_ms") (cl:setf mod-ms v))))))
        (cl:setf pos (cl:1+ tab))))
    (cl:if (cl:and (cl:integerp size) (cl:>= size 0) (cl:integerp mod-ms))
           (rt:make-result-ok
            (coalton:call-coalton-function
             mk-fn size
             (cl:if is-file coalton:True coalton:False)
             (cl:if is-dir coalton:True coalton:False)
             (cl:if readonly coalton:True coalton:False)
             mod-ms))
           (rt:make-result-err "blocking-file-metadata: malformed metadata TSV payload"))))

(coalton-toplevel

  (declare blocking-write-file-atomic (eff:HasBlocking :r => String * eff:Octets -> (eff:Effect :r eff:RuntimeError U64)))
  (define (blocking-write-file-atomic path data)
    "Atomically write `data` to `path` (temp file + fsync + rename) via cancel-aware `TokioBlocking`.
Returns the exact written byte count."
    (do
      (eff:require-non-empty path (eff:RtInvalidArg "blocking-write-file-atomic: path must not be empty"))
      (rt-handle <- (eff:eff-asks eff:blocking-handle))
      (eff:eff-bracket
       (eff:eff-interruptible
        (eff:await-runtime-op
         (fn (e op-id)
           (let ((rt (eff:runtime-handle-raw (eff:blocking-handle e))))
             (lisp (-> I32) (rt op-id path data)
               (ffi:tokio-submit-blocking-file-write-atomic rt op-id path data))))))
       (fn (ev _) (%release-blocking-event-payload rt-handle ev))
       (fn (ev)
         (let ((st (eff:async-event-status ev)))
           (if (== st 0)
               (eff:eff-succeed (eff:async-event-aux-id ev))
               (eff:eff-fail
                (eff:runtime-error-from-status
                 st (eff:runtime-last-error-detail
                     (eff:runtime-handle-raw rt-handle) st "blocking-write-file-atomic")))))))))

  (declare blocking-write-file-utf8-atomic (eff:HasBlocking :r => String * String -> (eff:Effect :r eff:RuntimeError U64)))
  (define (blocking-write-file-utf8-atomic path text)
    (blocking-write-file-atomic path (eff:octets-from-string text)))

  (declare blocking-file-metadata (eff:HasBlocking :r => String -> (eff:Effect :r eff:RuntimeError FileMetadata)))
  (define (blocking-file-metadata path)
    "Query file size, kind, readonly permission, and modified epoch ms via cancel-aware `TokioBlocking`."
    (do
      (eff:require-non-empty path (eff:RtInvalidArg "blocking-file-metadata: path must not be empty"))
      (rt-handle <- (eff:eff-asks eff:blocking-handle))
      (let mk = (the (U64 * Boolean * Boolean * Boolean * I64 -> FileMetadata) FileMetadata))
      (eff:eff-bracket
       (eff:eff-interruptible
        (eff:await-runtime-op
         (fn (e op-id)
           (let ((rt (eff:runtime-handle-raw (eff:blocking-handle e))))
             (lisp (-> I32) (rt op-id path)
               (ffi:tokio-submit-blocking-file-metadata rt op-id path))))))
       (fn (ev _) (%release-blocking-event-payload rt-handle ev))
       (fn (ev)
         (let ((st (eff:async-event-status ev)))
           (if (== st 0)
               (let ((raw (eff:async-event-read-utf8 ev)))
                 (eff:eff-map-error
                  eff:RtProtocolError
                  (eff:eff-from-result
                   (lisp (-> (Result String FileMetadata)) (raw mk)
                     (%parse-file-metadata-tsv raw mk)))))
               (eff:eff-fail
                (eff:runtime-error-from-status
                 st (eff:runtime-last-error-detail
                     (eff:runtime-handle-raw rt-handle) st "blocking-file-metadata"))))))))))
