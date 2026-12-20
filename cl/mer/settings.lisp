;;;; cl/mer/settings.lisp
;;;;
;;;; Pyramid application settings (`MerSettings`, `settings-spec`, `get-settings`,
;;;; `setting-get`, `setting-get-or`, `setting-required`, `setting-bool`, `setting-i64`)
;;;; backed strictly by Rust `crates/effect::config` overlaid on an explicit settings alist.

(cl:in-package #:mer)

(eff:def-record MerSettings (:make %make-mer-settings :accessors cl:nil)
  (:ms-entries       (:list (:tuple :string :string)))
  (:ms-max-env-bytes :ufix))

(cl:defmacro settings-spec (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `get-settings` (requires explicit `:max-env-bytes`):
     (mer:settings-spec :max-env-bytes cap \"app.name\" \"cafe\" :debug \"false\")"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "settings-spec expects key/value pairs, got ~S" opts))
  (cl:let ((max-env cl:nil)
           (pairs cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:if (cl:eq k :max-env-bytes)
             (cl:setf max-env v)
             (cl:let ((k-str (cl:if (cl:keywordp k)
                                    (cl:string-downcase (cl:symbol-name k))
                                    k)))
               (cl:push `(coalton-prelude:Tuple ,k-str ,v) pairs))))
    (cl:unless max-env
      (cl:error "settings-spec requires explicit :max-env-bytes (zero magic defaults)"))
    `(get-settings ,(cl:if pairs `(coalton:make-list ,@(cl:nreverse pairs)) 'coalton:Nil)
                   ,max-env)))

(coalton-toplevel

  (declare get-settings (eff:HasConfig :r => (List (Tuple String String)) * UFix -> (eff:Effect :r eff:ConfigError MerSettings)))
  (define (get-settings entries max-env-bytes)
    (do
      (_ <- (eff:require (> max-env-bytes 0)
                         (eff:ConfigInvalidValue "max-env-bytes"
                                                 "get-settings: max-env-bytes must be >= 1")))
      (eff:eff-succeed (MerSettings entries max-env-bytes))))

  (define (%lookup-setting-overlay key entries)
    (match entries
      ((Nil) None)
      ((Cons (Tuple k v) rest)
       (if (== k key) (Some v) (%lookup-setting-overlay key rest)))))

  (declare setting-get (eff:HasConfig :r => MerSettings * String -> (eff:Effect :r eff:ConfigError (Optional String))))
  (define (setting-get settings key)
    (cond
      ((eff:str-empty? key)
       (eff:eff-fail (eff:ConfigInvalidValue key "setting-get: key must not be empty")))
      ((== (.ms-max-env-bytes settings) 0)
       (eff:eff-fail (eff:ConfigInvalidValue key "setting-get: max-env-bytes must be >= 1")))
      (True
       (match (%lookup-setting-overlay key (.ms-entries settings))
         ((Some val) (eff:eff-succeed (Some val)))
         ((None)     (eff:config-get key))))))

  (declare setting-get-or (eff:HasConfig :r => MerSettings * String * String -> (eff:Effect :r eff:ConfigError String)))
  (define (setting-get-or settings key fallback)
    (eff:eff-map (fn (opt) (eff:opt-or fallback opt)) (setting-get settings key)))

  (declare setting-required (eff:HasConfig :r => MerSettings * String -> (eff:Effect :r eff:ConfigError String)))
  (define (setting-required settings key)
    (do
      (opt <- (setting-get settings key))
      (eff:eff-from-optional (fn () (eff:ConfigMissing key)) opt)))

  (declare setting-bool (eff:HasConfig :r => MerSettings * String -> (eff:Effect :r eff:ConfigError Boolean)))
  (define (setting-bool settings key)
    (do
      (raw <- (setting-required settings key))
      (let lc = (str:downcase raw))
      (cond
        ((or (== lc "true")  (== lc "1") (== lc "yes")) (eff:eff-succeed True))
        ((or (== lc "false") (== lc "0") (== lc "no"))  (eff:eff-succeed False))
        (True (eff:eff-fail (eff:ConfigInvalidValue
                             key (eff:cat "setting-bool: invalid boolean value: " raw)))))))

  (declare setting-i64 (eff:HasConfig :r => MerSettings * String -> (eff:Effect :r eff:ConfigError I64)))
  (define (setting-i64 settings key)
    (do
      (raw <- (setting-required settings key))
      (eff:eff-from-optional
       (fn () (eff:ConfigInvalidValue key (eff:cat "setting-i64: invalid 64-bit integer: " raw)))
       (eff:parse-i64 raw)))))
