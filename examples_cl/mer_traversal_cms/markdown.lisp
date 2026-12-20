;;;; examples_cl/mer_traversal_cms/markdown.lisp
;;;;
;;;; Safe Server-Side Markdown-to-HTML Renderer emitting strictly via `effect_html`
;;;; typed DSL (`#`/`##`/`###`, fenced ``` code blocks, `>` blockquotes, `-`/`*`
;;;; unordered lists, paragraphs, inline `` `code` `` and `**bold**`, and
;;;; `<p class="cms-preview-empty">No page content yet.</p>` when empty) —
;;;; ZERO raw HTML strings, ZERO `(lisp ...)`.

(cl:in-package #:mer-traversal-cms)

;;; Typed Markdown AST (Parsed Purely in Coalton, Rendered via `def-html`) ----

(eff:def-enum MdInlineKind (:sql cl:nil :html cl:nil :json cl:nil)
  (MdKindText "text")
  (MdKindCode "code")
  (MdKindBold "bold"))

(def-record MdInline (:accessors False)
  (:kind MdInlineKind)
  (:text :string))

(eff:def-enum MdBlockKind (:sql cl:nil :html cl:nil :json cl:nil)
  (MdKindH1    :h1)
  (MdKindH2    :h2)
  (MdKindH3    :h3)
  (MdKindFence :fence)
  (MdKindQuote :quote)
  (MdKindList  :list)
  (MdKindPara  :para))

(def-record MdBlock (:accessors False)
  (:kind    MdBlockKind)
  (:inlines (:list MdInline))
  (:code    :string)
  (:items   (:list (:list MdInline))))

;;; Pure Inline Parser (`` `code` `` and `**bold**`) --------------------------

(def-fn %cons-text ((txt :string) (acc (:list MdInline)) -> (:list MdInline))
  (if (non-empty? txt) (Cons (MdInline MdKindText txt) acc) acc))

(def-fn %parse-inline-split ((rest-str :string) (acc (:list MdInline)) -> (:list MdInline))
  (if (str-empty? rest-str)
      (reverse acc)
      (match (Tuple (eff:str-split-once "`" rest-str) (eff:str-split-once "**" rest-str))
        ((Tuple (Some (Tuple before-c after-c)) (Some (Tuple before-b after-b)))
         (if (<= (str:length before-c) (str:length before-b))
             (match (eff:str-split-once "`" after-c)
               ((Some (Tuple code tail))
                (if (non-empty? code)
                    (%parse-inline-split tail (Cons (MdInline MdKindCode code) (%cons-text before-c acc)))
                    (%parse-inline-split after-c (%cons-text (cat before-c "`") acc))))
               ((None) (reverse (%cons-text rest-str acc))))
             (match (eff:str-split-once "**" after-b)
               ((Some (Tuple bold tail))
                (if (non-empty? bold)
                    (%parse-inline-split tail (Cons (MdInline MdKindBold bold) (%cons-text before-b acc)))
                    (%parse-inline-split after-b (%cons-text (cat before-b "**") acc))))
               ((None) (reverse (%cons-text rest-str acc))))))
        ((Tuple (Some (Tuple before-c after-c)) (None))
         (match (eff:str-split-once "`" after-c)
           ((Some (Tuple code tail))
            (if (non-empty? code)
                (%parse-inline-split tail (Cons (MdInline MdKindCode code) (%cons-text before-c acc)))
                (%parse-inline-split after-c (%cons-text (cat before-c "`") acc))))
           ((None) (reverse (%cons-text rest-str acc)))))
        ((Tuple (None) (Some (Tuple before-b after-b)))
         (match (eff:str-split-once "**" after-b)
           ((Some (Tuple bold tail))
            (if (non-empty? bold)
                (%parse-inline-split tail (Cons (MdInline MdKindBold bold) (%cons-text before-b acc)))
                (%parse-inline-split after-b (%cons-text (cat before-b "**") acc))))
           ((None) (reverse (%cons-text rest-str acc)))))
        ((Tuple (None) (None))
         (reverse (%cons-text rest-str acc))))))

(def-fn parse-inline-md ((line :string) -> (:list MdInline))
  (%parse-inline-split line Nil))

;;; Pure Block Parser (Fences, Headings, Blockquotes, Lists, Paragraphs) ------

(eff:def-const %md-cr :string #.(cl:string #\Return))

(def-fn %strip-cr ((line :string) -> :string)
  (if (str-empty? line)
      ""
      (opt-or line (str:strip-suffix %md-cr line))))

(def-fn %is-fence-line? ((line :string) -> :bool)
  (opt-some? (str:strip-prefix "```" line)))

(def-fn %strip-list-item ((line :string) -> (:opt :string))
  (match (str:strip-prefix "- " line)
    ((Some body) (Some body))
    ((None)      (str:strip-prefix "* " line))))

(def-fn %consume-fence ((lines (:list :string)) (acc (:list :string)) -> (:tuple :string (:list :string)))
  (match lines
    ((Nil)
     (Tuple (join-with cms-nl (reverse acc)) Nil))
    ((Cons ln rest)
     (if (%is-fence-line? ln)
         (Tuple (join-with cms-nl (reverse acc)) rest)
         (%consume-fence rest (Cons ln acc))))))

(def-fn %consume-list ((lines (:list :string)) (acc (:list (:list MdInline)))
                       -> (:tuple (:list (:list MdInline)) (:list :string)))
  (match lines
    ((Nil) (Tuple (reverse acc) Nil))
    ((Cons ln rest)
     (match (%strip-list-item ln)
       ((Some item-text) (%consume-list rest (Cons (parse-inline-md item-text) acc)))
       ((None)           (Tuple (reverse acc) lines))))))

(def-fn %parse-blocks ((lines (:list :string)) (acc (:list MdBlock)) -> (:list MdBlock))
  (match lines
    ((Nil) (reverse acc))
    ((Cons ln rest)
     (cond
       ((str-empty? ln)
        (%parse-blocks rest acc))
       ((%is-fence-line? ln)
        (match (%consume-fence rest Nil)
          ((Tuple code-text after)
           (%parse-blocks after (Cons (MdBlock MdKindFence Nil code-text Nil) acc)))))
       (True
        (eff:cond-some
          ((body (str:strip-prefix "### " ln))
           (%parse-blocks rest (Cons (MdBlock MdKindH3 (parse-inline-md body) "" Nil) acc)))
          ((body (str:strip-prefix "## " ln))
           (%parse-blocks rest (Cons (MdBlock MdKindH2 (parse-inline-md body) "" Nil) acc)))
          ((body (str:strip-prefix "# " ln))
           (%parse-blocks rest (Cons (MdBlock MdKindH1 (parse-inline-md body) "" Nil) acc)))
          ((body (str:strip-prefix "> " ln))
           (%parse-blocks rest (Cons (MdBlock MdKindQuote (parse-inline-md body) "" Nil) acc)))
          ((_ (%strip-list-item ln))
           (match (%consume-list (Cons ln rest) Nil)
             ((Tuple items after)
              (%parse-blocks after (Cons (MdBlock MdKindList Nil "" items) acc)))))
          (:else
           (%parse-blocks rest (Cons (MdBlock MdKindPara (parse-inline-md ln) "" Nil) acc)))))))))

(def-fn parse-markdown-blocks ((source :string) -> (:list MdBlock))
  (if (str-empty? source)
      Nil
      (%parse-blocks (map %strip-cr (str:split #\Newline source)) Nil)))

;;; Typed `effect_html` DSL Emitters (Native Exhaustive `match`!) -------------

(def-html %emit-inline-span ((span MdInline))
  (match (.kind span)
    ((MdKindText) (.text span))
    ((MdKindCode) (:code (.text span)))
    ((MdKindBold) (:strong (.text span)))))

(def-html %emit-inlines ((spans (:list MdInline)))
  (each (sp spans)
    (%emit-inline-span sp)))

(def-html %emit-md-block ((blk MdBlock))
  (match (.kind blk)
    ((MdKindH1)    (:h1 (%emit-inlines (.inlines blk))))
    ((MdKindH2)    (:h2 (%emit-inlines (.inlines blk))))
    ((MdKindH3)    (:h3 (%emit-inlines (.inlines blk))))
    ((MdKindFence) (:pre (:code (.code blk))))
    ((MdKindQuote) (:blockquote (:p (%emit-inlines (.inlines blk)))))
    ((MdKindList)  (:ul (each (item (.items blk)) (:li (%emit-inlines item)))))
    ((MdKindPara)  (:p (%emit-inlines (.inlines blk))))))

(def-html markdown-prose ((source :string))
  "Render Markdown strictly through `effect_html`'s typed DSL (zero raw HTML strings)."
  (when-html (str-empty? source)
    (:p :class "cms-preview-empty" "No page content yet."))
  (when-html (non-empty? source)
    (each (blk (parse-markdown-blocks source))
      (%emit-md-block blk))))
