;;;; cl/mer/static.lisp
;;;;
;;;; Pyramid Static Views (`StaticViewSpec`, `serve-static-request`) delegating
;;;; strictly to Rust `effect-server-web:web-read-static-file-full` (preserving ALL
;;;; RFC 9110 headers and honoring `StaticViewSpec`'s `.dir`), plus `#:mer-vite`
;;;; `CacheBuster` joining asset paths strictly via Rust `srv:server-join-encoded-path`.

(cl:in-package #:mer)

;; StaticViewSpec & Path-Safe Static Serving -----------------------------------

(eff:def-record StaticViewSpec (:prefix static-view :make %make-static-view-spec)
  (:prefix        :string)
  (:dir           :string)
  (:cache-max-age :u32)
  (:immutable     :bool :accessor static-view-immutable?))

(cl:defmacro static-view (cl:&rest plist)
  "Data-driven `StaticViewSpec` builder (zero magic defaults):
   `(static-view :prefix \"/public\" :dir dir :max-age (seconds 1 h) :immutable False)`."
  (cl:unless (cl:evenp (cl:length plist))
    (cl:error "mer:static-view expects an even keyword plist, got ~S" plist))
  (cl:let ((prefix-expr cl:nil) (has-prefix cl:nil)
           (dir-expr cl:nil)    (has-dir cl:nil)
           (max-age-expr cl:nil) (has-max-age cl:nil)
           (imm-expr cl:nil)    (has-imm cl:nil))
    (cl:loop for (k v) on plist by #'cl:cddr do
      (cl:case k
        (:prefix    (cl:setf prefix-expr v has-prefix cl:t))
        (:dir       (cl:setf dir-expr v has-dir cl:t))
        (:max-age   (cl:setf max-age-expr v has-max-age cl:t))
        (:immutable (cl:setf imm-expr (cl:cond
                                        ((cl:member v '(cl:t coalton:True :true) :test #'cl:eq) 'coalton:True)
                                        ((cl:member v '(cl:nil coalton:Nil coalton:False :false) :test #'cl:eq) 'coalton:False)
                                        (cl:t v))
                             has-imm cl:t))
        (cl:otherwise
         (cl:error "Unknown mer:static-view key ~S (allowed: :prefix :dir :max-age :immutable)" k))))
    (cl:unless has-prefix  (cl:error "mer:static-view requires explicit :prefix"))
    (cl:unless has-dir     (cl:error "mer:static-view requires explicit :dir"))
    (cl:unless has-max-age (cl:error "mer:static-view requires explicit :max-age (zero magic defaults)"))
    (cl:unless has-imm     (cl:error "mer:static-view requires explicit :immutable (True/False)"))
    `(%make-static-view-spec ,prefix-expr ,dir-expr ,max-age-expr ,imm-expr)))

(coalton-toplevel

  (define (%web-error->mer-error err)
    (status-code->mer-error (web:web-error->status err) (web:web-error-message err)))

  (define (%strip-content-type-header hdrs)
    (match hdrs
      ((Nil) Nil)
      ((Cons h rest)
       (if (== (str:downcase (srv:header-pair-name h)) "content-type")
           (%strip-content-type-header rest)
           (Cons h (%strip-content-type-header rest))))))

  (declare serve-static-request (eff:HasWeb :r => StaticViewSpec * (MerRequest :ctx) -> (eff:Effect :r MerError MerResponse)))
  (define (serve-static-request spec req)
    "Serve a static file strictly via Rust `web:web-read-static-file-full`, honoring `.prefix`
     and `.dir` and preserving ALL RFC 9110 headers (`Content-Type`, `Cache-Control`, `ETag`,
     `Content-Range`, `Accept-Ranges`)."
    (let ((pfx-opt (if (eff:non-empty? (.prefix spec)) (Some (.prefix spec)) None))
          (dir-opt (if (eff:non-empty? (.dir spec))    (Some (.dir spec))    None)))
      (eff:eff-map
        (fn (file-resp)
          (%make-mer-response
           (web:static-file-status file-resp)
           (web:static-file-content-type file-resp)
           (%strip-content-type-header (web:static-file-headers file-resp))
           (web:static-file-body file-resp)
           srv:+response-flag-none+))
        (eff:eff-map-error
         %web-error->mer-error
         (web:web-read-static-file-full
          pfx-opt dir-opt (request-path req)
          (req-header req "range")
          (req-header req "if-none-match")
          (.cache-max-age spec)
          (.immutable spec))))))

  (declare make-mer-static-view-handler (StaticViewSpec -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError MerResponse))))
  (define (make-mer-static-view-handler spec)
    "Build a concrete `MerEnv` static-view handler for `def-app` `:static` auto-serving."
    (fn (req) (serve-static-request spec req))))

;;; ---------------------------------------------------------------------------
;;; `#:mer-vite` Cache Buster Backed Strictly by `effect-server-web` & Rust URLs
;;; ---------------------------------------------------------------------------

(cl:in-package #:mer-vite)

(coalton-toplevel

  (define-type CacheBuster
    (%ViteCacheBuster String)
    (%CustomCacheBuster String (String -> String)))

  (declare make-cache-buster (String * (String -> String) -> CacheBuster))
  (define (make-cache-buster url-prefix transform-fn) (%CustomCacheBuster url-prefix transform-fn))

  (declare vite-cache-buster (String -> CacheBuster))
  (define (vite-cache-buster url-prefix) (%ViteCacheBuster url-prefix))

  (declare %join-encoded-asset-url (String * String -> (Result web:WebError String)))
  (define (%join-encoded-asset-url prefix rel)
    (match (srv:server-join-encoded-path (eff:cat prefix "/" rel) Nil Nil None None None None)
      ((Ok url) (Ok url))
      ((Err e)  (Err (web:web-error-from-status (srv:server-error->status e)
                                                (srv:server-error-message e))))))

  (declare cache-buster-resolve (eff:HasWeb :r => CacheBuster * String -> (eff:Effect :r web:WebError String)))
  (define (cache-buster-resolve buster logical-key)
    (match buster
      ((%ViteCacheBuster prefix)
       (do
         (resolved <- (web:web-resolve-vite-asset logical-key))
         (eff:eff-from-result (%join-encoded-asset-url prefix resolved))))
      ((%CustomCacheBuster prefix transform-fn)
       (do
          (eff:require-non-empty logical-key
                                 (web:WebInvalidArg "cache-buster-resolve: logical-key must not be empty"))
          (eff:eff-from-result (%join-encoded-asset-url prefix (transform-fn logical-key))))))))
