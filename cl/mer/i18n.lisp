;;;; cl/mer/i18n.lisp
;;;;
;;;; Pyramid i18n API (`TranslationString`, `TranslationStringFactory`, `Localizer`,
;;;; `request-localizer`, `LocaleNegotiator`, `i18n-route-pregenerator`, `HreflangLink`,
;;;; `build-hreflang-links`) backed strictly by Rust `PinnedCatalog`
;;;; (`web:i18n-pin-catalog` + `web:catalog-translate` / `web:catalog-write-html-sink`),
;;;; RFC 9110 `q=`-weighted `web:web-negotiate-locale`, and `HtmlSink`.

(cl:in-package #:mer-i18n)

;; TranslationString, Localizer, LocaleNegotiator, & HreflangLink --------------

(eff:def-record TranslationString (:prefix translation :eq cl:t :make %make-translation-string)
  (:domain  :string)
  (:msgid   :string)
  (:default (:opt :string)))

(eff:def-record TranslationStringFactory (:prefix tsf :make make-translation-string-factory :accessors cl:nil)
  (:domain :string))

(eff:def-record Localizer (:sealed cl:t :prefix localizer :make %make-localizer)
  (:locale-name     :string)
  (:accept-language :string))

(eff:def-record LocaleNegotiator (:prefix ln :make %make-locale-negotiator :accessors cl:nil)
  (:default-locale :string)
  (:fn             ((mer:MerRequest eff:RawVal) -> (Optional String))))

(eff:def-record HreflangLink (:prefix hreflang :eq cl:t :make %make-hreflang-link)
  (:lang :string)
  (:href :string))

;;; Data-Driven Clojure/Malli i18n Builders -----------------------------------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %i18n-key-str (x)
    (cl:if (cl:keywordp x) (cl:string-downcase (cl:symbol-name x)) x))

  (cl:defun %i18n-opt-str (x)
    (cl:cond
      ((cl:or (cl:null x) (cl:eq x 'coalton:Nil) (cl:eq x 'coalton-prelude:None)) 'coalton-prelude:None)
      ((cl:and (cl:consp x) (cl:eq (cl:first x) 'coalton-prelude:Some)) x)
      (cl:t `(coalton-prelude:Some ,x))))

  (cl:defun %i18n-primary-subtag (canon)
    (cl:let ((dash (cl:position #\- canon)))
      (cl:string-downcase (cl:if dash (cl:subseq canon 0 dash) canon)))))

(cl:defmacro translation-string (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `TranslationString`:
     (mer-i18n:translation-string :key :welcome :domain \"app\" :default \"Welcome\")
     (mer-i18n:translation-string :welcome :default \"Welcome\")"
  (cl:let ((domain "")
           (msgid cl:nil)
           (def-expr 'coalton-prelude:None)
           (rest opts))
    (cl:when (cl:and (cl:consp rest)
                     (cl:not (cl:member (cl:first rest) '(:domain :key :default) :test #'cl:eq)))
      (cl:setf msgid (%i18n-key-str (cl:pop rest))))
    (cl:unless (cl:evenp (cl:length rest))
      (cl:error "mer-i18n:translation-string expects even keyword options, got ~S" opts))
    (cl:loop :for (k v) :on rest :by #'cl:cddr :do
      (cl:case k
        (:domain  (cl:setf domain (%i18n-key-str v)))
        (:key     (cl:setf msgid (%i18n-key-str v)))
        (:default (cl:setf def-expr (%i18n-opt-str v)))
        (cl:otherwise (cl:error "Unknown mer-i18n:translation-string option ~S (allowed: :domain :key :default)" k))))
    (cl:unless msgid (cl:error "mer-i18n:translation-string requires :key"))
    `(%make-translation-string ,domain ,msgid ,def-expr)))

(cl:defmacro localizer (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `Localizer`:
     (mer-i18n:localizer :locale :fr-FR :accept-language \"fr-FR,en-US;q=0.5\")"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer-i18n:localizer requires an even keyword plist, got ~S" opts))
  (cl:let ((loc-expr cl:nil)
           (accept-expr cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:locale
         (cl:setf loc-expr (cl:if (cl:keywordp v) (web:canonicalize-bcp47-keyword v) v)))
        (:accept-language
         (cl:setf accept-expr v))
        (cl:otherwise (cl:error "Unknown mer-i18n:localizer option ~S (allowed: :locale :accept-language)" k))))
    (cl:unless loc-expr (cl:error "mer-i18n:localizer requires :locale"))
    `(%make-localizer ,loc-expr ,(cl:or accept-expr loc-expr))))

(cl:defmacro hreflang-link (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `HreflangLink`:
     (mer-i18n:hreflang-link :lang :fr :href \"http://cafe.mer.test/fr/menu\")"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer-i18n:hreflang-link requires an even keyword plist, got ~S" opts))
  (cl:let ((lang-expr cl:nil)
           (href-expr cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:lang (cl:setf lang-expr (%i18n-key-str v)))
        (:href (cl:setf href-expr v))
        (cl:otherwise (cl:error "Unknown mer-i18n:hreflang-link option ~S" k))))
    (cl:unless lang-expr (cl:error "mer-i18n:hreflang-link requires :lang"))
    (cl:unless href-expr (cl:error "mer-i18n:hreflang-link requires :href"))
    `(%make-hreflang-link ,lang-expr ,href-expr)))

(cl:defmacro i18n-pregenerator (cl:&rest args)
  "Concise builder for `i18n-route-pregenerator` accepting keyword `:lang`:
     (mer-i18n:i18n-pregenerator :en)
     (mer-i18n:i18n-pregenerator :lang :en)"
  (cl:cond
    ((cl:= (cl:length args) 1)
     `(i18n-route-pregenerator ,(%i18n-key-str (cl:first args))))
    ((cl:and (cl:= (cl:length args) 2) (cl:eq (cl:first args) :lang))
     `(i18n-route-pregenerator ,(%i18n-key-str (cl:second args))))
    (cl:t
     (cl:error "mer-i18n:i18n-pregenerator expects `(i18n-pregenerator :en)` or `(i18n-pregenerator :lang :en)`, got ~S" args))))

(coalton-toplevel

  (declare tsf-call (TranslationStringFactory * String * (Optional String) -> TranslationString))
  (define (tsf-call factory msgid default-text)
    (TranslationString (.domain factory) msgid default-text))

  ;; Localizer Backed Strictly by Rust PinnedCatalog ---------------------------

  (declare %effective-accept-language (Localizer -> String))
  (define (%effective-accept-language loc)
    (if (eff:non-empty? (localizer-accept-language loc))
        (localizer-accept-language loc)
        (localizer-locale-name loc)))

  (declare %translate-pinned-with-fallback
           (web:PinnedCatalog * String * String * (Optional String)
            -> (eff:Effect :r web:WebError web:LocalizedTranslation)))
  (define (%translate-pinned-with-fallback pinned fallback-loc key default-opt)
    (eff:eff-catch-all
     (web:catalog-translate pinned key)
     (fn (err)
       (match (Tuple err default-opt)
         ((Tuple (web:WebNotFound _) (Some fallback))
          (eff:eff-succeed (web:LocalizedTranslation fallback-loc fallback)))
         (_ (eff:eff-fail err))))))

  (declare localizer-translate (eff:HasI18n :r => Localizer * TranslationString -> (eff:Effect :r web:WebError web:LocalizedTranslation)))
  (define (localizer-translate loc ts)
    "Translate `ts` against ONE request-pinned Rust catalog generation (`web:i18n-pin-catalog`)."
    (let ((dom (.domain ts))
          (msgid (.msgid ts))
          (def-opt (.default ts)))
      (do
        (pinned <- (web:i18n-pin-catalog (%effective-accept-language loc)))
        (if (eff:str-empty? dom)
            (%translate-pinned-with-fallback pinned (localizer-locale-name loc) msgid def-opt)
            (eff:eff-catch-all
             (web:catalog-translate pinned (eff:cat dom ":" msgid))
             (fn (err)
               (match err
                 ((web:WebNotFound _) (%translate-pinned-with-fallback pinned (localizer-locale-name loc) msgid def-opt))
                 (_ (eff:eff-fail err)))))))))

  (declare localizer-pluralize
           (eff:HasI18n :r => Localizer * String * String * I64
            -> (eff:Effect :r web:WebError web:LocalizedTranslation)))
  (define (localizer-pluralize loc singular-key plural-key count)
    (do
      (pinned <- (web:i18n-pin-catalog (%effective-accept-language loc)))
      (web:catalog-translate pinned (if (== count 1) singular-key plural-key))))

  (declare localizer-write-html-sink (eff:HasI18n :r => Localizer * String * html:HtmlSink -> (eff:Effect :r web:WebError Unit)))
  (define (localizer-write-html-sink loc key sink)
    (do
      (pinned <- (web:i18n-pin-catalog (%effective-accept-language loc)))
      (tr <- (web:catalog-translate pinned key))
      (match tr
        ((web:LocalizedTranslation _ txt)
         (eff:eff-map-error
          (fn (he) (web:web-error-from-status (html:html-error->status he) (html:html-error-message he)))
          (html:html-sink-text sink txt))))))

  ;; Request Helpers & LocaleNegotiator (RFC 9110 `q=`-Weighted in Rust) -------

  (declare request-localizer ((mer:MerRequest :ctx) -> Localizer))
  (define (request-localizer req)
    (mer:request-reify
     req "mer:localizer"
     (fn ()
       (let* ((loc-name (mer:request-locale-name req))
              (accept-hdr (match (mer:req-header req "accept-language")
                            ((Some hdr) (if (eff:non-empty? hdr) hdr loc-name))
                            ((None)     loc-name))))
         (%make-localizer loc-name accept-hdr)))))

  (declare request-pinned-catalog ((eff:HasI18n :r) => (mer:MerRequest :ctx) -> (eff:Effect :r web:WebError web:PinnedCatalog)))
  (define (request-pinned-catalog req)
    "Pin and reify ONE Rust `web:PinnedCatalog` generation on `req` for its negotiated locale."
    (let* ((loc (match (request-locale-negotiator req)
                  ((Some neg) (negotiate-request-locale neg req))
                  ((None)
                   (let ((cur (mer:request-locale-name req)))
                     (if (eff:non-empty? cur) cur "en-US")))))
           (cache-key (eff:cat "mer:i18n:pinned:" loc)))
      (match (mer:request-reified-get req cache-key)
        ((Some raw) (eff:eff-succeed (lisp (-> web:PinnedCatalog) (raw) raw)))
        ((None)
         (do
           (pinned <- (web:i18n-pin-catalog loc))
           (_ <- (eff:eff-sync (fn () (mer:request-reified-set req cache-key (lisp (-> eff:RawVal) (pinned) pinned)))))
           (eff:eff-succeed pinned))))))

  (define %i18n-locales-bag-key "mer:cfg:i18n-locales")

  (declare request-supported-locales ((mer:MerRequest :ctx) -> (List String)))
  (define (request-supported-locales req)
    (match (mer:request-reified-get req %i18n-locales-bag-key)
      ((None) Nil)
      ((Some raw) (lisp (-> (List String)) (raw) raw))))

  (declare request-bind-supported-locales ((mer:MerRequest :ctx) * (List String) -> Unit))
  (define (request-bind-supported-locales req locales)
    (mer:request-reified-set req %i18n-locales-bag-key (lisp (-> eff:RawVal) (locales) locales)))

  (declare %string-member? (String * (List String) -> Boolean))
  (define (%string-member? target xs)
    (match xs
      ((Nil) False)
      ((Cons h rest) (or (== h target) (%string-member? target rest)))))

  (declare make-locale-route-predicate ((List String) * String -> mer:RoutePredicate))
  (define (make-locale-route-predicate locales param-name)
    "Build a Pyramid route predicate validating `{param-name}` against configured `:i18n` `:locales`."
    (mer:PredCustom
     (eff:cat "i18n-locale:" param-name)
     (fn (req)
       (match (mer:request-match-param req param-name)
         ((Some raw) (%string-member? raw locales))
         ((None)     False)))))

  (declare %request-first-path-segment ((mer:MerRequest :ctx) -> (Optional String)))
  (define (%request-first-path-segment req)
    "Extract the first non-empty path segment of `req` (e.g. `\"/fr-CA/foo\"` -> `Some \"fr-CA\"`)."
    (let ((p (mer:request-path req)))
      (lisp (-> (Optional String)) (p)
        (cl:let* ((trimmed (cl:string-left-trim "/" p))
                  (slash   (cl:position #\/ trimmed))
                  (seg     (cl:if slash (cl:subseq trimmed 0 slash) trimmed)))
          (cl:if (cl:plusp (cl:length seg))
                 (coalton:call-coalton-function coalton-prelude:Some seg)
                 (coalton:coalton coalton-prelude:None))))))

  (define %locale-negotiator-bag-key "mer:cfg:locale-negotiator")

  (declare request-locale-negotiator ((mer:MerRequest :ctx) -> (Optional LocaleNegotiator)))
  (define (request-locale-negotiator req)
    (match (mer:request-reified-get req %locale-negotiator-bag-key)
      ((None) None)
      ((Some raw) (Some (lisp (-> LocaleNegotiator) (raw) raw)))))

  (declare request-bind-locale-negotiator ((mer:MerRequest :ctx) * LocaleNegotiator -> Unit))
  (define (request-bind-locale-negotiator req neg)
    (mer:request-reified-set req %locale-negotiator-bag-key (lisp (-> eff:RawVal) (neg) neg)))

  (declare negotiate-request-locale (LocaleNegotiator * (mer:MerRequest :ctx) -> String))
  (define (negotiate-request-locale negotiator req)
    (let* ((ctx (mer:request-context req))
           (erased (mer:request-with-context req (lisp (-> eff:RawVal) (ctx) ctx))))
      (match ((.fn negotiator) erased)
        ((Some chosen)
         (if (eff:non-empty? chosen) chosen (.default-locale negotiator)))
        ((None)
         (let ((existing (mer:request-locale-name req)))
           (if (eff:non-empty? existing) existing (.default-locale negotiator)))))))

  (declare %try-locale-sources ((List (Optional String)) * (List (Tuple String String)) -> (Optional String)))
  (define (%try-locale-sources candidates mapping)
    "Evaluate locale sources in priority order using Rust RFC 9110 `q=`-weighted `web:web-negotiate-locale`."
    (match candidates
      ((Nil) None)
      ((Cons opt rest)
       (match opt
         ((None) (%try-locale-sources rest mapping))
         ((Some raw)
          (if (eff:str-blank? raw)
              (%try-locale-sources rest mapping)
              (match (web:web-negotiate-locale raw mapping "")
                ((Ok matched)
                 (if (eff:non-empty? matched)
                     (Some matched)
                     (%try-locale-sources rest mapping)))
                ((Err _) (%try-locale-sources rest mapping))))))))))

(effect-internal:defmacro! locale-negotiator (cl:&key ((:default default-loc) cl:nil)
                                                      ((:map locale-map) cl:nil)
                                                      ((:locales locale-list) cl:nil)
                                                      ((:sources locale-sources) cl:nil))
  "Data-driven Clojure/Malli builder for `LocaleNegotiator`:
     (mer-i18n:locale-negotiator
       :default :en-US
       :locales (:en-US :fr-FR)
       :sources ((:match-param :lang) (:header :x-cafe-locale) (:header :accept-language)))"
  (cl:labels ((norm-bcp47 (x)
                (cl:cond
                  ((cl:or (cl:stringp x) (cl:keywordp x)) (web:canonicalize-bcp47-keyword x))
                  (cl:t (cl:error "locale-negotiator: expected locale string or keyword, got ~S" x))))
              (norm-key (x)
                (cl:string-downcase
                 (cl:if (cl:symbolp x) (cl:symbol-name x) (cl:string x)))))
    (cl:unless default-loc
      (cl:error "locale-negotiator requires explicit :default locale (zero magic defaults)"))
    (cl:let* ((def-str (norm-bcp47 default-loc))
              (expanded-from-locales
                (cl:loop :for loc :in locale-list
                         :for canon = (norm-bcp47 loc)
                         :for full-key = (cl:string-downcase canon)
                         :for prim-key = (%i18n-primary-subtag canon)
                         :nconc (cl:if (cl:string= prim-key full-key)
                                       (cl:list (cl:list prim-key canon))
                                       (cl:list (cl:list prim-key canon)
                                                (cl:list full-key canon)))))
              (all-pairs
                (cl:append
                 expanded-from-locales
                 (cl:mapcar (cl:lambda (pair)
                              (cl:unless (cl:and (cl:consp pair) (cl:= (cl:length pair) 2))
                                (cl:error "locale-negotiator :map entry must be (from to), got ~S" pair))
                              (cl:list (norm-key (cl:first pair))
                                       (norm-bcp47 (cl:second pair))))
                            locale-map)))
              (map-expr
                (cl:if (cl:null all-pairs)
                       'coalton:Nil
                       `(coalton:make-list
                         ,@(cl:mapcar (cl:lambda (pair)
                                        `(coalton-prelude:Tuple ,(cl:first pair) ,(cl:second pair)))
                                      all-pairs))))
              (src-exprs
                (cl:mapcar
                 (cl:lambda (src)
                   (cl:unless (cl:and (cl:consp src)
                                      (cl:or (cl:eq (cl:first src) :path-prefix)
                                             (cl:= (cl:length src) 2)))
                     (cl:error "locale-negotiator :sources entry must be (:match-param|:query-param|:header name) or (:path-prefix), got ~S" src))
                   (cl:case (cl:first src)
                     (:path-prefix `(%request-first-path-segment ,g!req))
                     (:match-param `(mer:request-match-param ,g!req ,(norm-key (cl:second src))))
                     (:query-param `(mer:request-query-param ,g!req ,(norm-key (cl:second src))))
                     (:header      `(mer:req-header          ,g!req ,(norm-key (cl:second src))))
                     (cl:otherwise (cl:error "locale-negotiator: unknown source kind ~S" (cl:first src)))))
                 (cl:or locale-sources '((:header :accept-language))))))
      `(%make-locale-negotiator
        ,def-str
        (coalton:fn (,g!req)
          (%try-locale-sources (coalton:make-list ,@src-exprs) ,map-expr))))))

(coalton-toplevel

  ;; SEO /{lang}/... Pregenerator & HreflangLink Builder -----------------------

  (define (%params-has-key? key pairs)
    (match pairs
      ((Nil) False)
      ((Cons (Tuple k _) rest) (or (== k key) (%params-has-key? key rest)))))

  (define (%params-remove-key key pairs)
    (match pairs
      ((Nil) Nil)
      ((Cons (Tuple k v) rest)
       (if (== k key) (%params-remove-key key rest) (Cons (Tuple k v) (%params-remove-key key rest))))))

  (define (%params-replace-key key val pairs)
    (match pairs
      ((Nil) (singleton (Tuple key val)))
      ((Cons (Tuple k v) rest)
       (if (== k key)
           (Cons (Tuple key val) (%params-remove-key key rest))
           (Cons (Tuple k v) (%params-replace-key key val rest))))))

  (declare i18n-route-pregenerator (String -> mer:UrlPregenerator))
  (define (i18n-route-pregenerator default-lang)
    (mer::%make-url-pregenerator
     "i18n-lang"
     (fn (active-locale params opts)
       (if (%params-has-key? "lang" params)
           (Tuple params opts)
           (let ((lang (if (eff:non-empty? active-locale) active-locale default-lang)))
             (Tuple (Cons (Tuple "lang" lang) params) opts))))))

  (define (%build-hreflang-loop req route-name base-params locales opts acc)
    (match locales
      ((Nil) (eff:eff-succeed (reverse acc)))
      ((Cons lang rest)
       (do
         (href <- (mer:route-url-with-options
                   req route-name (%params-replace-key "lang" lang base-params) None opts))
         (%build-hreflang-loop req route-name base-params rest opts
                               (Cons (HreflangLink lang href) acc))))))

  (declare build-hreflang-links (eff:HasRuntime :r => (mer:MerRequest :ctx) * String * (List (Tuple String String)) * (List String) * mer:UrlOptions -> (eff:Effect :r effect-server:ServerError (List HreflangLink))))
  (define (build-hreflang-links req route-name base-params supported-locales opts)
    (%build-hreflang-loop req route-name base-params supported-locales opts Nil))

  (declare %build-locale-paths-loop
           (eff:HasRuntime :r => (mer:MerRequest :ctx) * String * (List (Tuple String String)) * (List String) * (List HreflangLink)
            -> (eff:Effect :r mer:MerError (List HreflangLink))))
  (define (%build-locale-paths-loop req route-name base-params locales acc)
    (match locales
      ((Nil) (eff:eff-succeed (reverse acc)))
      ((Cons lang rest)
       (do
         (href <- (eff:eff-map-error
                   (fn (e) (mer:status-code->mer-error (effect-server:server-error->status e)
                                                       (effect-server:server-error-message e)))
                   (mer:route-path req route-name (%params-replace-key "lang" lang base-params))))
         (%build-locale-paths-loop req route-name base-params rest (Cons (HreflangLink lang href) acc))))))

  (declare request-locale-links
           (eff:HasRuntime :r => (mer:MerRequest :ctx) * String -> (eff:Effect :r mer:MerError (List HreflangLink))))
  (define (request-locale-links req fallback-route-name)
    "Build locale-switch `HreflangLink`s for ALL configured `:i18n` `:locales` on the current route (falling back to `fallback-route-name` on unmatched/non-localized routes)."
    (let* ((locales (request-supported-locales req))
           (cur-route (mer:request-route-name req))
           (base-params (mer:request-matchdict req))
           (target-route (if (and (eff:non-empty? cur-route) (%params-has-key? "lang" base-params))
                             cur-route
                             fallback-route-name)))
      (%build-locale-paths-loop req target-route base-params locales Nil)))

  (declare locale-link-href ((List HreflangLink) * String -> String))
  (define (locale-link-href links target-lang)
    (match links
      ((Nil) "/")
      ((Cons lk rest)
       (if (== (.lang lk) target-lang) (.href lk) (locale-link-href rest target-lang))))))

(cl:defmacro hreflang-links (req route cl:&key ((:locales locale-list) cl:nil)
                                               ((:params param-expr) 'coalton:Nil)
                                               ((:opts opt-expr) '(mer:default-url-options)))
  "Data-driven Clojure/Malli builder for `build-hreflang-links`:
     (mer-i18n:hreflang-links req :menu :locales (:en :fr))"
  (cl:unless locale-list
    (cl:error "mer-i18n:hreflang-links requires explicit :locales list (e.g. (:en :fr))"))
  (cl:let ((r-str (%i18n-key-str route))
           (loc-expr (cl:if (cl:consp locale-list)
                            `(coalton:make-list ,@(cl:mapcar #'%i18n-key-str locale-list))
                            locale-list)))
    `(build-hreflang-links ,req ,r-str ,param-expr ,loc-expr ,opt-expr)))
