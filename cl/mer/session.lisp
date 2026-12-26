;;;; cl/mer/session.lisp
;;;;
;;;; Pyramid `ISessionFactory` and request-reified `MerSession` (`request-session`)
;;;; delegating Encrypt-then-MAC session state, FIFO flash messaging, invalidation,
;;;; and `Set-Cookie` emission directly to `effect-ring`'s `ring:RingSession`.

(cl:in-package #:mer)

(eff:def-record MerSession (:prefix %ms :accessors cl:nil)
  (:inner ring:RingSession))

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
      (from-budget `(mer-session-factory-from-budget ,from-budget))
      ((cl:and msg-cap cookie-cap) `(%make-mer-encrypted-session-factory ,msg-cap ,cookie-cap))
      (cl:t (cl:error "mer:session-factory requires :from-budget or both :max-message-bytes and :max-cookie-bytes")))))

(coalton-toplevel

  ;; Typed Request-Scoped Encrypted Session Handle (Backed by `ring:RingSession`)

  (declare make-mer-session (String * UFix * UFix -> (Result MerError MerSession)))
  (define (make-mer-session raw-cookie max-message-bytes max-cookie-bytes)
    (match (ring:make-ring-session raw-cookie max-message-bytes max-cookie-bytes)
      ((Ok inner) (Ok (MerSession inner)))
      ((Err e)    (Err (ring-error->mer-error e)))))

  (declare session-cookie (MerSession -> String))
  (define (session-cookie sess) (ring:ring-session-cookie (.inner sess)))

  (declare session-changed? (MerSession -> Boolean))
  (define (session-changed? sess) (ring:ring-session-changed? (.inner sess)))

  (declare session-invalidated? (MerSession -> Boolean))
  (define (session-invalidated? sess) (ring:ring-session-invalidated? (.inner sess)))

  (declare session-mark-changed (MerSession -> Unit))
  (define (session-mark-changed sess)
    (let ((inner (.inner sess)))
      (progn
        (eff:run-effect-sync
         (the (eff:Effect Unit Unit Unit)
              (ring::%ring-session-commit! inner (ring:ring-session-cookie inner) (ring:ring-session-invalidated? inner)))
         Unit)
        Unit)))

  (declare session-set-cookie-header (MerSession -> (Optional String)))
  (define (session-set-cookie-header sess) (ring:ring-session-set-cookie (.inner sess)))

  (declare session-flash (eff:HasIdentity :r => MerSession * String -> (eff:Effect :r MerError String)))
  (define (session-flash sess message)
    (eff:eff-map-error ring-error->mer-error (ring:ring-session-flash (.inner sess) message)))

  (declare session-pop-flash (eff:HasIdentity :r => MerSession -> (eff:Effect :r MerError (Optional String))))
  (define (session-pop-flash sess)
    (eff:eff-map-error ring-error->mer-error (ring:ring-session-pop-flash (.inner sess))))

  (declare session-peek-flash (eff:HasIdentity :r => MerSession -> (eff:Effect :r MerError (Optional String))))
  (define (session-peek-flash sess)
    (eff:eff-map-error ring-error->mer-error (ring:ring-session-peek-flash (.inner sess))))

  (declare session-invalidate (eff:HasIdentity :r => MerSession -> (eff:Effect :r MerError String)))
  (define (session-invalidate sess)
    (eff:eff-map-error ring-error->mer-error (ring:ring-session-invalidate (.inner sess))))

  ;; Pyramid ISessionFactory, MerEncryptedSessionFactory, & request-session ----

  (define-class (ISessionFactory :fac)
    (open-request-session (:fac * (MerRequest :ctx) -> (Result MerError MerSession))))

  (declare %make-mer-encrypted-session-factory (UFix * UFix -> (Result MerError MerEncryptedSessionFactory)))
  (define (%make-mer-encrypted-session-factory max-message-bytes max-cookie-bytes)
    (match (id:encrypted-cookie-session-factory max-message-bytes max-cookie-bytes)
      ((Err e)    (Err (%identity-error->mer-error e)))
      ((Ok inner) (Ok (MerEncryptedSessionFactory inner)))))

  (declare mer-session-factory-from-budget (eff:RawVal -> (Result MerError MerEncryptedSessionFactory)))
  (define (mer-session-factory-from-budget budget-plist)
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
    "Idempotently register ONE `Set-Cookie` response callback for `sess` on `req`."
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
                  ((Some hdr) (ring:response-add-header resp "set-cookie" hdr))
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
