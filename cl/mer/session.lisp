;;;; cl/mer/session.lisp
;;;;
;;;; Pyramid `ISessionFactory`, request-reified `MerSession` (`request-session`)
;;;; backed by typed Coalton `eff:Ref %SessionState`, FIFO flash messaging (with
;;;; zero-re-encryption `id:identity-session-flash-peek`), invalidation, and
;;;; automatic FIFO `Set-Cookie` commit backed strictly by Rust `identity_rs`
;;;; Encrypt-then-MAC session cookies.

(cl:in-package #:mer)

(eff:def-record %SessionState (:prefix %ss :accessors cl:nil)
  (:cookie      :string)
  (:changed     :bool)
  (:invalidated :bool)
  (:set-cookie  (:opt :string)))

(eff:def-record MerSession (:prefix %ms :accessors cl:nil)
  (:state            (eff:Ref %SessionState))
  (:max-msg-bytes    :ufix)
  (:max-cookie-bytes :ufix))

(eff:def-record MerEncryptedSessionFactory (:prefix %mesf :accessors cl:nil)
  (:inner id:EncryptedCookieSessionFactory))

(cl:defmacro session-factory (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `MerEncryptedSessionFactory`:
     (mer:session-factory :from-budget budget)
     (mer:session-factory :max-message-bytes msg-cap :max-cookie-bytes cookie-cap)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:session-factory requires an even keyword plist, got ~S" opts))
  (cl:let ((from-budget cl:nil)
           (msg-cap cl:nil)
           (cookie-cap cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:from-budget       (cl:setf from-budget v))
        (:max-message-bytes (cl:setf msg-cap v))
        (:max-cookie-bytes  (cl:setf cookie-cap v))
        (cl:otherwise (cl:error "Unknown mer:session-factory option ~S (allowed: :from-budget :max-message-bytes :max-cookie-bytes)" k))))
    (cl:cond
      (from-budget `(session-factory-from-budget ,from-budget))
      ((cl:and msg-cap cookie-cap) `(%make-mer-encrypted-session-factory ,msg-cap ,cookie-cap))
      (cl:t (cl:error "mer:session-factory requires :from-budget or both :max-message-bytes and :max-cookie-bytes")))))

(coalton-toplevel

  ;; Typed Request-Scoped Encrypted Session Handle -----------------------------

  (declare make-mer-session (String * UFix * UFix -> (Result MerError MerSession)))
  (define (make-mer-session raw-cookie max-message-bytes max-cookie-bytes)
    (cond
      ((== max-message-bytes 0)
       (Err (HttpInternalServerError "make-mer-session: max-message-bytes must be >= 1")))
      ((== max-cookie-bytes 0)
       (Err (HttpInternalServerError "make-mer-session: max-cookie-bytes must be >= 1")))
      (True
       (match (eff:run-effect-sync
               (the (eff:Effect Unit Unit (eff:Ref %SessionState))
                    (eff:ref-make (%SessionState raw-cookie False False None)))
               Unit)
         ((eff:Succeeded state-ref)
          (Ok (MerSession state-ref max-message-bytes max-cookie-bytes)))
         (_
          (Err (HttpInternalServerError "make-mer-session: failed to initialize session state Ref")))))))

  (declare %read-session-state (MerSession -> %SessionState))
  (define (%read-session-state sess)
    (match (eff:run-effect-sync
            (the (eff:Effect Unit Unit %SessionState) (eff:ref-get (.state sess)))
            Unit)
      ((eff:Succeeded st) st)
      (_ (%SessionState "" False False None))))

  (declare session-cookie (MerSession -> String))
  (define (session-cookie sess) (.cookie (%read-session-state sess)))

  (declare session-changed? (MerSession -> Boolean))
  (define (session-changed? sess) (.changed (%read-session-state sess)))

  (declare session-invalidated? (MerSession -> Boolean))
  (define (session-invalidated? sess) (.invalidated (%read-session-state sess)))

  (declare session-mark-changed (MerSession -> Unit))
  (define (session-mark-changed sess)
    (progn
      (eff:run-effect-sync
       (the (eff:Effect Unit Unit Unit)
            (eff:ref-update (.state sess)
                            (fn (st) (%SessionState (.cookie st) True (.invalidated st) (.set-cookie st)))))
       Unit)
      Unit))

  (declare session-set-cookie-header (MerSession -> (Optional String)))
  (define (session-set-cookie-header sess) (.set-cookie (%read-session-state sess)))

  (declare %session-commit-update (MerSession * String * Boolean -> (eff:Effect :r :e Unit)))
  (define (%session-commit-update sess new-cookie invalidated?)
    (eff:ref-set (.state sess)
                 (%SessionState (if invalidated? "" new-cookie)
                                True
                                invalidated?
                                (Some new-cookie))))

  (declare session-flash (eff:HasIdentity :r => MerSession * String -> (eff:Effect :r MerError String)))
  (define (session-flash sess message)
    (do
      (st <- (eff:ref-get (.state sess)))
      (res <-
        (eff:eff-map-error
         %identity-error->mer-error
         (id:identity-session-flash (.cookie st) (id:FlashPush message))))
      (match res
        ((id:FlashPushed set-cookie)
         (do
           (_ <- (%session-commit-update sess set-cookie False))
           (eff:eff-succeed set-cookie)))
        (_ (eff:eff-fail (HttpInternalServerError "session-flash: unexpected flash result"))))))

  (declare session-pop-flash (eff:HasIdentity :r => MerSession -> (eff:Effect :r MerError (Optional String))))
  (define (session-pop-flash sess)
    (do
      (st <- (eff:ref-get (.state sess)))
      (let raw = (.cookie st))
      (if (or (.invalidated st) (eff:str-empty? raw))
          (eff:eff-succeed None)
          (eff:eff-catch-all
           (do
             (res <-
               (eff:eff-map-error
                %identity-error->mer-error
                (id:identity-session-flash raw id:FlashPop)))
             (match res
               ((id:FlashPopped msg-opt set-cookie)
                (do
                  (_ <- (%session-commit-update sess set-cookie False))
                  (eff:eff-succeed msg-opt)))
               (_ (eff:eff-fail (HttpInternalServerError "session-pop-flash: unexpected flash result")))))
           (fn (err)
             (match err
               ((HttpUnauthorized _) (eff:eff-succeed None))
               (_                    (eff:eff-fail err))))))))

  (declare session-peek-flash (eff:HasIdentity :r => MerSession -> (eff:Effect :r MerError (Optional String))))
  (define (session-peek-flash sess)
    "Peek the oldest flash message via Rust `id:identity-session-flash` `FlashPeek` (zero re-encryption)."
    (do
      (st <- (eff:ref-get (.state sess)))
      (let raw = (.cookie st))
      (if (or (.invalidated st) (eff:str-empty? raw))
          (eff:eff-succeed None)
          (eff:eff-map
           id:flash-result-message
           (eff:eff-map-error
            %identity-error->mer-error
            (id:identity-session-flash raw id:FlashPeek))))))

  (declare session-invalidate (eff:HasIdentity :r => MerSession -> (eff:Effect :r MerError String)))
  (define (session-invalidate sess)
    (do
      (st <- (eff:ref-get (.state sess)))
      (clear-cookie <-
        (eff:eff-map-error
         %identity-error->mer-error
         (id:identity-logout (.cookie st))))
      (_ <- (%session-commit-update sess clear-cookie True))
      (eff:eff-succeed clear-cookie)))

  ;; Pyramid ISessionFactory, MerEncryptedSessionFactory, & request-session ----

  (define-class (ISessionFactory :fac)
    (open-request-session (:fac * (MerRequest :ctx) -> (Result MerError MerSession))))

  (declare %make-mer-encrypted-session-factory (UFix * UFix -> (Result MerError MerEncryptedSessionFactory)))
  (define (%make-mer-encrypted-session-factory max-message-bytes max-cookie-bytes)
    (match (id:encrypted-cookie-session-factory max-message-bytes max-cookie-bytes)
      ((Err e)    (Err (%identity-error->mer-error e)))
      ((Ok inner) (Ok (MerEncryptedSessionFactory inner)))))

  (declare session-factory-from-budget (eff:RawVal -> (Result MerError MerEncryptedSessionFactory)))
  (define (session-factory-from-budget budget-plist)
    "Derive `MerEncryptedSessionFactory` message & cookie byte caps mathematically from `verified-budget`."
    (let ((msg-cap    (lisp (-> UFix) (budget-plist)
                        (effect-budget:budget-identity-cap-bytes budget-plist :divisor 2)))
          (cookie-cap (lisp (-> UFix) (budget-plist)
                        (effect-budget:budget-identity-cap-bytes budget-plist))))
      (%make-mer-encrypted-session-factory msg-cap cookie-cap)))

  (define %session-factory-bag-key "mer:cfg:session-factory")

  (declare request-session-factory ((MerRequest :ctx) -> (Optional MerEncryptedSessionFactory)))
  (define (request-session-factory req)
    (match (request-reified-get req %session-factory-bag-key)
      ((None) None)
      ((Some raw) (Some (lisp (-> MerEncryptedSessionFactory) (raw) raw)))))

  (declare request-bind-session-factory ((MerRequest :ctx) * MerEncryptedSessionFactory -> Unit))
  (define (request-bind-session-factory req factory)
    (request-reified-set req %session-factory-bag-key (lisp (-> eff:RawVal) (factory) factory)))

  (define-instance (ISessionFactory MerEncryptedSessionFactory)
    (define (open-request-session factory req)
      (let ((raw-cookie (eff:opt-or "" (req-header req "cookie")))
            (inner (.inner factory)))
        (make-mer-session raw-cookie
                          (id:factory-max-message-bytes inner)
                          (id:factory-max-cookie-bytes inner)))))

  (declare %ensure-session-cookie-callback! ((MerRequest :ctx) * MerSession -> Unit))
  (define (%ensure-session-cookie-callback! req sess)
    "Idempotently register ONE `Set-Cookie` response callback for `sess` on `req` (Bug #3 fix)."
    (match (request-reified-get req "mer:session:cookie-cb")
      ((Some _) Unit)
      ((None)
       (progn
         (request-reified-set req "mer:session:cookie-cb" (lisp (-> eff:RawVal) () cl:t))
         (add-response-callback
          req
          (fn (_r resp)
            (if (or (session-changed? sess) (session-invalidated? sess))
                (match (session-set-cookie-header sess)
                  ((Some hdr) (response-with-cookie resp hdr))
                  ((None)     resp))
                resp)))))))

  (declare request-session (ISessionFactory :fac => :fac * (MerRequest :ctx) -> (Result MerError MerSession)))
  (define (request-session factory req)
    (match (request-reified-get req "mer:session")
      ((Some raw-sess) (Ok (lisp (-> MerSession) (raw-sess) raw-sess)))
      ((None)
       (do
         (sess <- (open-request-session factory req))
         (progn
           (request-reified-set req "mer:session" (lisp (-> eff:RawVal) (sess) sess))
           (%ensure-session-cookie-callback! req sess)
           (Ok sess)))))))
