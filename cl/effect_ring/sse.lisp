;;;; cl/effect_ring/sse.lisp
;;;;
;;;; Fast-Twitch-style Server-Sent Events (`text/event-stream`) and Datastar v1
;;;; SSE streaming backed strictly by Rust `crates/effect_server` chunked streams
;;;; and `crates/effect_html` (`datastar-patch-elements`, `datastar-patch-signals`).

(cl:in-package #:effect-ring)

(coalton-toplevel

  (declare %format-sse-data-lines (String -> String))
  (define (%format-sse-data-lines raw)
    (lisp (-> String) (raw)
      (cl:with-output-to-string (out)
        (cl:let ((start 0)
                 (len (cl:length raw)))
          (cl:if (cl:zerop len)
                 (cl:write-string "data: \n" out)
                 (cl:loop
                   (cl:let ((nl (cl:position #\Newline raw :start start)))
                     (cl:write-string "data: " out)
                     (cl:let* ((end (cl:or nl len))
                               (line-end (cl:if (cl:and (cl:> end start)
                                                        (cl:char= (cl:char raw (cl:1- end)) #\Return))
                                                (cl:1- end)
                                                end)))
                       (cl:write-string raw out :start start :end line-end)
                       (cl:write-char #\Newline out))
                     (cl:if nl
                            (cl:setf start (cl:1+ nl))
                            (cl:return)))))))))

  (declare %format-sse-event (SseEvent -> String))
  (define (%format-sse-event ev)
    (let ((ev-line (match (.name ev)
                     ((Some n) (eff:cat "event: " n (eff:cat (lisp (-> String) () (cl:string #\Newline)))))
                     ((None)   "")))
          (id-line (match (.id ev)
                     ((Some i) (eff:cat "id: " i (lisp (-> String) () (cl:string #\Newline))))
                     ((None)   "")))
          (rt-line (match (.retry ev)
                     ((Some r) (eff:cat "retry: " (eff:u64->string (lisp (-> U64) (r) r))
                                        (lisp (-> String) () (cl:string #\Newline))))
                     ((None)   ""))))
      (eff:cat ev-line id-line rt-line (%format-sse-data-lines (.data ev))
               (lisp (-> String) () (cl:string #\Newline)))))

  (declare sse-send-event ((SseWriter :r) * SseEvent -> (eff:Effect :r RingError Unit)))
  (define (sse-send-event writer ev)
    "Emit one formatted RFC 8895 Server-Sent Event frame onto `writer`."
    (eff:eff-map-error into-ring-error
                       ((.push writer) (eff:octets-from-string (%format-sse-event ev)))))

  (declare sse-send-data ((SseWriter :r) * String -> (eff:Effect :r RingError Unit)))
  (define (sse-send-data writer data)
    "Emit a data-only SSE message onto `writer`."
    (sse-send-event writer (%make-sse-event None None None data)))

  (declare sse-send-comment ((SseWriter :r) * String -> (eff:Effect :r RingError Unit)))
  (define (sse-send-comment writer comment)
    "Emit an SSE keepalive comment line (`: <comment>\\n\\n`) onto `writer`."
    (let ((nl (lisp (-> String) () (cl:string #\Newline))))
      (eff:eff-map-error into-ring-error
                         ((.push writer) (eff:octets-from-string (eff:cat ": " comment nl nl))))))

  (declare sse-send-retry ((SseWriter :r) * U64 -> (eff:Effect :r RingError Unit)))
  (define (sse-send-retry writer retry-ms)
    "Emit an RFC 8895 SSE reconnection time directive (`retry: <ms>\\n\\n`) onto `writer`."
    (let ((nl (lisp (-> String) () (cl:string #\Newline))))
      (eff:eff-map-error into-ring-error
                         ((.push writer) (eff:octets-from-string (eff:cat "retry: " (eff:u64->string retry-ms) nl nl))))))

  (declare sse-patch-elements
           (eff:HasHtml :r => (SseWriter :r) * html:DatastarMode * String * (html:HtmlSink -> (eff:Effect :r html:HtmlError Unit))
            -> (eff:Effect :r RingError Unit)))
  (define (sse-patch-elements writer mode selector render-fn)
    "Render typed HTML via regional `HtmlSink` and emit a Datastar v1 `datastar-patch-elements` SSE frame."
    (do
      (frame <- (eff:eff-map-error
                 into-ring-error
                 (html:with-html-sink
                   (fn (sink)
                     (do
                       (render-fn sink)
                       (html:datastar-patch-elements sink selector mode))))))
      (eff:eff-map-error into-ring-error ((.push writer) (eff:octets-from-string frame)))))

  (declare sse-patch-signals
           ((eff:HasHtml :r) (eff:HasRuntime :r) (eff:JsonEncode :a) => (SseWriter :r) * :a
            -> (eff:Effect :r RingError Unit)))
  (define (sse-patch-signals writer payload)
    "Serialize `payload` via Rust regional `JsonWriter` and emit a Datastar v1 `datastar-patch-signals` SSE frame."
    (do
      (frame <- (eff:eff-map-error into-ring-error (html:datastar-patch-signals payload)))
      (eff:eff-map-error into-ring-error ((.push writer) (eff:octets-from-string frame)))))

  (declare %default-sse-headers (Void -> (List srv:HeaderPair)))
  (define (%default-sse-headers)
    (make-list
     (srv:make-header-pair "content-type" "text/event-stream; charset=utf-8")
     (srv:make-header-pair "cache-control" "no-cache")))

  (declare sse-response (((SseWriter :r) -> (eff:Effect :r RingError Unit)) -> (RingResponse :r)))
  (define (sse-response stream-fn)
    "Build a Ring `200 OK` Server-Sent Events streaming `RingResponse`."
    (%make-ring-response 200 (%default-sse-headers) (BodySse (make-sse-spec stream-fn)) None Nil))

  (declare datastar-sse-response (((SseWriter :r) -> (eff:Effect :r RingError Unit)) -> (RingResponse :r)))
  (define (datastar-sse-response stream-fn)
    "Build a Datastar v1 SSE streaming `RingResponse`."
    (sse-response stream-fn)))

;;; Data-Driven SSE Event Builder (`ring:sse-event`) --------------------------

(rt:defmacro! sse-event (cl:&rest opts)
  "Data-driven Clojure/Ring builder for `SseEvent`:
     (ring:sse-event :event \"tick\" :id \"42\" :retry 3000 :data \"hello\")"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:sse-event requires an even keyword plist, got ~S" opts))
  (cl:let ((ev-name 'coalton-prelude:None)
           (ev-id   'coalton-prelude:None)
           (retry   'coalton-prelude:None)
           (data    ""))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:event (cl:setf ev-name `(coalton-prelude:Some ,v)))
        (:id    (cl:setf ev-id   `(coalton-prelude:Some ,v)))
        (:retry (cl:setf retry   `(coalton-prelude:Some ,v)))
        (:data  (cl:setf data    v))
        (cl:otherwise
         (cl:error "Unknown ring:sse-event key ~S (allowed: :event :id :retry :data)" k))))
    `(%make-sse-event ,ev-name ,ev-id ,retry ,data)))
