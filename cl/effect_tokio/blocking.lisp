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
