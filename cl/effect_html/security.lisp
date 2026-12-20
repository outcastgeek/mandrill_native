;;;; cl/effect_html/security.lisp
;;;;
;;;; Security and typed attribute value coercion helpers backed strictly by
;;;; Rust `crates/effect_html::HtmlSink`.

(in-package #:effect-html)

(coalton-toplevel

  (declare csrf-hidden-input (HtmlSink * String * String -> (eff:Effect :r HtmlError Unit)))
  (define (csrf-hidden-input sink field-name token)
    (do
      (eff:require-non-empty field-name (HtmlInvalidArg "csrf-hidden-input: field-name must not be empty"))
      (eff:require-non-empty token (HtmlInvalidArg "csrf-hidden-input: token must not be empty"))
      (html-sink-open-tag sink "input" False)
      (html-sink-attr sink "type" "hidden")
      (html-sink-attr sink "name" field-name)
      (html-sink-attr sink "value" token)))

  ;; Typed `{placeholder}` & HTML attribute formatting (`I18nArg`) -------------

  (define-class (I18nArg :a)
    (i18n-arg-str (:a -> String)))

  (define-instance (I18nArg String)  (define (i18n-arg-str s) s))
  (define-instance (I18nArg Boolean) (define (i18n-arg-str b) (if b "true" "false"))))

(cl:macrolet
    ((def-int-i18n-arg (cl:&rest types)
       `(coalton-toplevel
          ,@(cl:mapcar
             (cl:lambda (ty)
               `(define-instance (I18nArg ,ty)
                  (define (i18n-arg-str n)
                    (lisp (-> String) (n) (cl:format cl:nil "~D" n)))))
             types))))
  (def-int-i18n-arg I64 I32 U64 U32 UFix IFix Integer))

(coalton-toplevel

  (declare html-sink-attr-val ((I18nArg :a) => HtmlSink * String * :a -> (eff:Effect :r HtmlError Unit)))
  (define (html-sink-attr-val sink name val)
    "Emit an HTML attribute formatting `val` via `I18nArg` (`String` is zero-overhead identity;
     covers all integers, `Boolean`, every `def-id`, and every `def-enum`)."
    (html-sink-attr sink name (i18n-arg-str val))))
