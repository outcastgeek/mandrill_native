;;;; cl/effect_ring/websocket.lisp
;;;;
;;;; Complete Ring Spec 1.5.1 §3 WebSocket API backed strictly by Rust
;;;; `crates/effect_server` (`effect-server:ws-send-text`, `ws-send-bytes`,
;;;; `ws-send-ping`, `ws-send-pong`, `ws-close`) with RFC 6455 default auto-pong.

(cl:in-package #:effect-ring)

(coalton-toplevel

  ;; Ring SPEC §3.1 Upgrade Detection -----------------------------------------

  (declare upgrade-request? (RingRequest -> Boolean))
  (define (upgrade-request? req)
    "Return `True` when `req` is an RFC 6455 WebSocket upgrade request (Ring SPEC §3.1)."
    (.is-websocket req))

  ;; Ring SPEC §3.3 Socket Operations (`WsSocket`) ----------------------------

  (declare ws-open? (WsSocket -> (eff:Effect :r :e Boolean)))
  (define (ws-open? sock)
    "Return whether `sock` is currently open (Ring SPEC §3.3 `open?`)."
    (eff:ref-get (%ws-open-ref sock)))

  (declare %ws-mark-closed! (WsSocket -> (eff:Effect :r :e Unit)))
  (define (%ws-mark-closed! sock)
    (eff:ref-set (%ws-open-ref sock) False))

  (declare ws-send-text (eff:HasRuntime :r => WsSocket * String -> (eff:Effect :r RingError Unit)))
  (define (ws-send-text sock text)
    "Send a UTF-8 text frame over `sock` (Ring SPEC §3.3 `send`)."
    (eff:eff-map-error into-ring-error (srv:server-ws-send-text (.ws-conn-id sock) text)))

  (declare ws-send-bytes (eff:HasRuntime :r => WsSocket * eff:Octets -> (eff:Effect :r RingError Unit)))
  (define (ws-send-bytes sock data)
    "Send a binary frame over `sock` (Ring SPEC §3.3 `send`)."
    (eff:eff-map-error into-ring-error (srv:server-ws-send-bytes (.ws-conn-id sock) data)))

  (declare ws-ping (eff:HasRuntime :r => WsSocket * eff:Octets -> (eff:Effect :r RingError Unit)))
  (define (ws-ping sock data)
    "Send an RFC 6455 Ping control frame (<= 125 bytes) over `sock` (Ring SPEC §3.3 `ping`)."
    (eff:eff-map-error into-ring-error (srv:ws-send-ping (.ws-conn-id sock) data)))

  (declare ws-pong (eff:HasRuntime :r => WsSocket * eff:Octets -> (eff:Effect :r RingError Unit)))
  (define (ws-pong sock data)
    "Send an RFC 6455 Pong control frame (<= 125 bytes) over `sock` (Ring SPEC §3.3 `pong`)."
    (eff:eff-map-error into-ring-error (srv:ws-send-pong (.ws-conn-id sock) data)))

  (declare ws-close (eff:HasRuntime :r => WsSocket * U16 * String -> (eff:Effect :r RingError Unit)))
  (define (ws-close sock code reason)
    "Send an RFC 6455 Close frame (`code` + UTF-8 `reason`) and mark `sock` closed (Ring SPEC §3.3 `close`)."
    (do
      (_ <- (%ws-mark-closed! sock))
      (eff:eff-map-error into-ring-error (srv:server-ws-close (.ws-conn-id sock) code reason))))

  (declare ws-response ((WsListener :r) * (Optional String) -> (RingResponse :r)))
  (define (ws-response listener subprotocol)
    "Build a Ring SPEC §3.1 WebSocket upgrade `RingResponse` (`101 Switching Protocols`)."
    (%make-ring-response
     101 Nil
     (BodyWebSocket (make-ws-upgrade-spec listener subprotocol))
     None Nil)))

;;; Data-Driven Clojure-Style Listener Builder (`ring:ws-listener`) -----------

(rt:defmacro! ws-listener (cl:&rest opts)
  "Data-driven Clojure/Ring builder for `WsListener` (Ring SPEC §3.2):
     (ring:ws-listener
       :on-open    (fn (sock) (ws-send-text sock \"welcome\"))
       :on-message (fn (sock msg) (ws-send-text sock (eff:cat \"echo:\" msg)))
       :on-bytes   (fn (sock oct) (ws-send-bytes sock oct))
       :on-ping    (fn (sock data) (ws-pong sock data))
       :on-pong    (fn (sock data) (eff:eff-unit))
       :on-error   (fn (sock err) (eff:eff-unit))
       :on-close   (fn (sock code reason) (eff:eff-unit)))"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:ws-listener requires an even keyword plist, got ~S" opts))
  (cl:let ((on-open    'coalton-prelude:None)
           (on-message 'coalton-prelude:None)
           (on-bytes   'coalton-prelude:None)
           (on-ping    'coalton-prelude:None)
           (on-pong    'coalton-prelude:None)
           (on-error   'coalton-prelude:None)
           (on-close   'coalton-prelude:None))
    (cl:labels ((wrap-opt (v)
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton-prelude:None)) 'coalton-prelude:None)
                    ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                    (cl:t `(coalton-prelude:Some ,v)))))
      (cl:loop :for (k v) :on opts :by #'cl:cddr :do
        (cl:case k
          (:on-open    (cl:setf on-open    (wrap-opt v)))
          (:on-message (cl:setf on-message (wrap-opt v)))
          (:on-bytes   (cl:setf on-bytes   (wrap-opt v)))
          (:on-ping    (cl:setf on-ping    (wrap-opt v)))
          (:on-pong    (cl:setf on-pong    (wrap-opt v)))
          (:on-error   (cl:setf on-error   (wrap-opt v)))
          (:on-close   (cl:setf on-close   (wrap-opt v)))
          (cl:otherwise
           (cl:error "Unknown ring:ws-listener key ~S (allowed: :on-open :on-message :on-bytes :on-ping :on-pong :on-error :on-close)" k)))))
    `(%make-ws-listener ,on-open ,on-message ,on-bytes ,on-ping ,on-pong ,on-error ,on-close)))
