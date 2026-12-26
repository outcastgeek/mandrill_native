;;;; cl/mer/events.lisp
;;;;
;;;; All 6 Pyramid lifecycle events (`EvtApplicationCreated`, `EvtNewRequest`,
;;;; `EvtBeforeTraversal`, `EvtContextFound`, `EvtBeforeRender`, `EvtNewResponse`),
;;;; typed event payloads, `SubscriberEntry`, and `notify-subscribers`.

(cl:in-package #:mer)

(coalton-toplevel

  (repr :enum)
  (derive Eq)
  (define-type MerEventKind
    EvtApplicationCreated
    EvtNewRequest
    EvtBeforeTraversal
    EvtContextFound
    EvtBeforeRender
    EvtNewResponse)

  (define-type (MerLifecycleEvent :r)
    (ApplicationCreatedEvent String)
    (NewRequestEvent (MerRequest eff:RawVal))
    (BeforeTraversalEvent (MerRequest eff:RawVal))
    (ContextFoundEvent (MerRequest eff:RawVal))
    (BeforeRenderEvent (MerRequest eff:RawVal) String eff:RawVal)
    (NewResponseEvent (MerRequest eff:RawVal) (ring:RingResponse :r)))

  (define (%lifecycle-event-kind ev)
    (match ev
      ((ApplicationCreatedEvent _) EvtApplicationCreated)
      ((NewRequestEvent _)         EvtNewRequest)
      ((BeforeTraversalEvent _)    EvtBeforeTraversal)
      ((ContextFoundEvent _)       EvtContextFound)
      ((BeforeRenderEvent _ _ _)   EvtBeforeRender)
      ((NewResponseEvent _ _)      EvtNewResponse))))

(eff:def-record (SubscriberEntry :r) (:prefix subscriber :make make-subscriber-entry-with-predicates)
  (:event-kind MerEventKind)
  (:name       :string)
  (:predicates (:list ViewPredicate))
  (:handler    ((MerLifecycleEvent :r) -> (eff:Effect :r MerError Unit))))

(coalton-toplevel

  (declare make-subscriber-entry
           (MerEventKind * String * ((MerLifecycleEvent :r) -> (eff:Effect :r MerError Unit)) -> (SubscriberEntry :r)))
  (define (make-subscriber-entry kind name handler)
    (make-subscriber-entry-with-predicates kind name Nil handler)))

(cl:defmacro subscriber (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `SubscriberEntry`:
     (mer:subscriber :event :before-render :name \"my-sub\" [:predicates ((:method :get))] :handler fn)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:subscriber requires an even keyword plist, got ~S" opts))
  (cl:let ((ev-expr cl:nil)
           (name-expr "")
           (preds-expr 'coalton:Nil)
           (fn-expr cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:event
         (cl:setf ev-expr
                  (cl:case v
                    (:application-created 'EvtApplicationCreated)
                    (:new-request         'EvtNewRequest)
                    (:before-traversal    'EvtBeforeTraversal)
                    (:context-found       'EvtContextFound)
                    (:before-render       'EvtBeforeRender)
                    (:new-response        'EvtNewResponse)
                    (cl:otherwise         v))))
        (:name (cl:setf name-expr (cl:if (cl:keywordp v) (cl:string-downcase (cl:symbol-name v)) v)))
        (:predicates
         (cl:setf preds-expr
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton:Nil)) 'coalton:Nil)
                    ((cl:and (cl:consp v) (cl:consp (cl:first v)) (cl:keywordp (cl:caar v)))
                     `(view-predicates ,@v))
                    (cl:t v))))
        (:handler (cl:setf fn-expr v))
        (cl:otherwise (cl:error "Unknown mer:subscriber option ~S (allowed: :event :name :predicates :handler)" k))))
    (cl:unless ev-expr (cl:error "mer:subscriber requires :event"))
    (cl:unless fn-expr (cl:error "mer:subscriber requires :handler"))
    `(make-subscriber-entry-with-predicates ,ev-expr ,name-expr ,preds-expr ,fn-expr)))

(coalton-toplevel

  (define (%event-request-opt ev)
    (match ev
      ((ApplicationCreatedEvent _) None)
      ((NewRequestEvent r)         (Some r))
      ((BeforeTraversalEvent r)    (Some r))
      ((ContextFoundEvent r)       (Some r))
      ((BeforeRenderEvent r _ _)   (Some r))
      ((NewResponseEvent r _)      (Some r))))

  (define (%subscriber-predicates-match? preds ev)
    (match preds
      ((Nil) True)
      (_
       (match (%event-request-opt ev)
         ((None)     False)
         ((Some req) (evaluate-view-predicates preds req))))))

  (declare %notify-loop (MerEventKind * (List (SubscriberEntry :r)) * (MerLifecycleEvent :r) -> (eff:Effect :r MerError Unit)))
  (define (%notify-loop target-kind subs ev)
    (match subs
      ((Nil) (eff:eff-unit))
      ((Cons entry rest)
       (if (and (== (.event-kind entry) target-kind)
                (%subscriber-predicates-match? (.predicates entry) ev))
           (do
             (_ <- ((.handler entry) ev))
             (%notify-loop target-kind rest ev))
           (%notify-loop target-kind rest ev)))))

  (declare notify-subscribers ((List (SubscriberEntry :r)) * (MerLifecycleEvent :r) -> (eff:Effect :r MerError Unit)))
  (define (notify-subscribers subs ev)
    (%notify-loop (%lifecycle-event-kind ev) subs ev)))
