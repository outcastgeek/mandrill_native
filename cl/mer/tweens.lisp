;;;; cl/mer/tweens.lisp
;;;;
;;;; Pyramid Layer-2 Tweens (`INGRESS` -> custom `:over`/`:under` -> `EXCVIEW` -> `MAIN`)
;;;; and first-class `Effect` subrequest dispatch (`invoke-subrequest`).

(cl:in-package #:mer)

(coalton-toplevel

  ;; Canonical Tween Anchor Sentinels ------------------------------------------

  (declare tween-ingress String)
  (define tween-ingress "INGRESS")
  (declare tween-excview String)
  (define tween-excview "EXCVIEW")
  (declare tween-main String)
  (define tween-main    "MAIN"))

(eff:def-record (TweenSpec :r :ctx) (:prefix tween-spec :make %make-tween-spec)
  (:name    :string)
  (:over    (:list :string))
  (:under   (:list :string))
  (:factory (((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r)))
             -> ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r))))))

(cl:defmacro tween-spec (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `TweenSpec`:
     (mer:tween-spec :name :outer-audit :over (:excview) :under (:ingress) :factory fn)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:tween-spec requires an even keyword plist, got ~S" opts))
  (cl:labels ((norm-ref (x)
                (cl:cond
                  ((cl:eq x :ingress) 'tween-ingress)
                  ((cl:eq x :excview) 'tween-excview)
                  ((cl:eq x :main)    'tween-main)
                  ((cl:keywordp x)    (cl:substitute #\: #\/ (cl:string-downcase (cl:symbol-name x))))
                  (cl:t               x)))
              (norm-ref-list (v)
                (cl:cond
                  ((cl:or (cl:null v) (cl:eq v 'coalton:Nil)) 'coalton:Nil)
                  ((cl:consp v) `(coalton:make-list ,@(cl:mapcar #'norm-ref v)))
                  (cl:t `(coalton:make-list ,(norm-ref v))))))
    (cl:let ((name-expr cl:nil)
             (over-expr 'coalton:Nil)
             (under-expr 'coalton:Nil)
             (fac-expr cl:nil))
      (cl:loop :for (k v) :on opts :by #'cl:cddr :do
        (cl:case k
          (:name    (cl:setf name-expr (norm-ref v)))
          (:over    (cl:setf over-expr (norm-ref-list v)))
          (:under   (cl:setf under-expr (norm-ref-list v)))
          (:factory (cl:setf fac-expr v))
          (cl:otherwise (cl:error "Unknown mer:tween-spec option ~S (allowed: :name :over :under :factory)" k))))
      (cl:unless name-expr (cl:error "mer:tween-spec requires :name"))
      (cl:unless fac-expr  (cl:error "mer:tween-spec requires :factory"))
      `(%make-tween-spec ,name-expr ,over-expr ,under-expr ,fac-expr))))

(coalton-toplevel

  ;; Composition, Built-In EXCVIEW, & Subrequests ------------------------------

  (declare compose-tweens ((List (TweenSpec :r :ctx)) * ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r))) -> ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r)))))
  (define (compose-tweens ordered-tweens main-handler)
    (match ordered-tweens
      ((Nil) main-handler)
      ((Cons spec rest) ((.factory spec) (compose-tweens rest main-handler)))))

  (declare excview-tween-factory (((MerRequest :ctx) * MerError -> (eff:Effect :r MerError (ring:RingResponse :r))) -> (((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r))) -> ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r))))))
  (define (excview-tween-factory exception-dispatcher)
    "Catch typed `MerError` on `Failed` via `eff-catch-all`, letting defects/interrupts propagate."
    (fn (next-handler)
      (fn (req)
        (eff:eff-catch-all (next-handler req)
                           (fn (err) (exception-dispatcher req err))))))

  (declare invoke-subrequest (((MerRequest :sub-ctx) -> (eff:Effect :r MerError (ring:RingResponse :r))) * (List (TweenSpec :r :sub-ctx)) * Boolean * (MerRequest :sub-ctx) -> (eff:Effect :r MerError (ring:RingResponse :r))))
  (define (invoke-subrequest dispatch-fn tweens use-tweens? subrequest)
    (let ((handler (if use-tweens? (compose-tweens tweens dispatch-fn) dispatch-fn)))
      (handler subrequest))))
