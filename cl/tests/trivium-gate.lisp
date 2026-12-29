;;;; cl/tests/trivium-gate.lisp
;;;;
;;;; EXTREME Workspace-Wide Automated Trivium + Clojure Immutable Data/FP +
;;;; Let Over Lambda Anti-Grammar-Explosion & Anti-Drift Gate (Hard Build Blocker).
;;;;
;;;; Applies automatically to ALL Common Lisp + Coalton code across the ENTIRE
;;;; workspace: `cl/`, `examples_cl/`, AND ANY future project directory added
;;;; anywhere in the repository (plus standalone directories/repos via CLI flags).
;;;;
;;;; Run via:
;;;;   sbcl --non-interactive --load cl/tests/trivium-gate.lisp
;;;;   sbcl --non-interactive --load cl/tests/trivium-gate.lisp -- --all
;;;;   sbcl --non-interactive --load cl/tests/trivium-gate.lisp -- --dir apps_cl/my_app
;;;;   sbcl --non-interactive --load cl/tests/trivium-gate.lisp -- --root /path/to/repo
;;;;
;;;; Enforces all 14 Universal Gates (CL_COALTON_TRIVIUM.md) & all 7 Operational Laws
;;;; (AGENTS.md) via live SBCL package introspection + real S-expression AST auditing.
;;;;
;;;; Exits with code 0 ONLY when 0 violations exist; exits with code 1 otherwise.

(in-package #:cl-user)

(defpackage #:trivium-gate
  (:use #:cl)
  (:export #:run-trivium-gate))

(in-package #:trivium-gate)

(defparameter *workspace-root*
  (truename
   (merge-pathnames
    #P"../../"
    (make-pathname :name nil :type nil :defaults (or *load-truename* *compile-file-truename*)))))

(defparameter *violations* nil)

(defun record-violation (category location detail)
  (push (list category location detail) *violations*))

;;; 1. File Discovery & Safe S-Expression AST Reader --------------------------

(defparameter *ignored-directories*
  '(".git" ".jj" ".idea" ".cargo" ".zig-cache" "zig-out"
    "target" "dist" "node_modules" "scratch"
    "crates" "csrc" "mpkgs" "examples" "native_build"
    "third_party" "quicklisp" "public" "locales")
  "Non-Common-Lisp, build-artifact, or vendor directories skipped during workspace-wide discovery.")

(defun %walk-files (root ext)
  (let ((acc nil))
    (labels ((rec (dir)
               (dolist (entry (directory (merge-pathnames #P"*.*" dir)))
                 (when (and (pathname-name entry)
                            (string-equal (or (pathname-type entry) "") ext))
                   (push entry acc)))
               (dolist (sub (directory (merge-pathnames #P"*/" dir)))
                 (let ((last-dir (car (last (pathname-directory sub)))))
                   (unless (member last-dir *ignored-directories* :test #'string-equal)
                     (rec sub))))))
      (when (probe-file root) (rec root)))
    (sort acc #'string< :key #'namestring)))

(defun %rel-path (p)
  (let ((full (namestring p))
        (base (namestring *workspace-root*)))
    (if (and (>= (length full) (length base))
             (string= full base :end1 (length base)))
        (subseq full (length base))
        full)))

(defun %read-file-text (path)
  (with-open-file (in path :direction :input :external-format :utf-8)
    (let ((s (make-string (file-length in))))
      (let ((n (read-sequence s in)))
        (subseq s 0 n)))))

(defun %read-forms (path)
  "Read top-level S-expressions from PATH into tagged AST nodes without interning into host packages."
  (let* ((text (%read-file-text path))
         (len  (length text))
         (pos  0)
         (forms nil))
    (labels ((ws-p (ch) (member ch '(#\Space #\Tab #\Newline #\Return #\Page) :test #'char=))
             (delim-p (ch) (or (ws-p ch) (member ch '(#\( #\) #\" #\; #\' #\` #\, #\#) :test #'char=)))
             (skip-ws ()
               (loop while (< pos len) do
                 (let ((ch (char text pos)))
                   (cond
                     ((ws-p ch) (incf pos))
                     ((char= ch #\;)
                      (loop while (and (< pos len) (not (char= (char text pos) #\Newline)))
                            do (incf pos)))
                     ((and (char= ch #\#) (< (1+ pos) len) (char= (char text (1+ pos)) #\|))
                      (incf pos 2)
                      (loop with depth = 1
                            while (and (< pos len) (plusp depth)) do
                              (cond
                                ((and (char= (char text pos) #\#) (< (1+ pos) len) (char= (char text (1+ pos)) #\|))
                                 (incf depth) (incf pos 2))
                                ((and (char= (char text pos) #\|) (< (1+ pos) len) (char= (char text (1+ pos)) #\#))
                                 (decf depth) (incf pos 2))
                                (t (incf pos)))))
                     (t (return))))))
             (read-string ()
               (incf pos)
               (with-output-to-string (out)
                 (loop while (< pos len) do
                   (let ((ch (char text pos)))
                     (incf pos)
                     (cond
                       ((char= ch #\\)
                        (when (< pos len)
                          (write-char (char text pos) out)
                          (incf pos)))
                       ((char= ch #\") (return))
                       (t (write-char ch out)))))))
             (read-atom ()
               (let ((start pos))
                 (loop while (and (< pos len) (not (delim-p (char text pos)))) do
                   (when (and (char= (char text pos) #\\) (< (1+ pos) len))
                     (incf pos))
                   (incf pos))
                 (let ((tok (subseq text start pos)))
                   (cond
                     ((string= tok "") nil)
                     ((char= (char tok 0) #\:) (list :kw (string-upcase tok)))
                     ((and (plusp (length tok))
                           (every (lambda (c) (or (digit-char-p c) (char= c #\-))) tok)
                           (some #'digit-char-p tok))
                      (let ((n (ignore-errors (parse-integer tok))))
                        (if n (list :int n tok) (list :sym (string-upcase tok)))))
                     (t (list :sym (string-upcase tok)))))))
             (read-one ()
               (skip-ws)
               (when (>= pos len) (return-from read-one :eof))
               (let ((ch (char text pos)))
                 (cond
                   ((char= ch #\()
                    (incf pos)
                    (let ((items nil))
                      (loop do
                        (skip-ws)
                        (when (or (>= pos len) (char= (char text pos) #\)))
                          (when (< pos len) (incf pos))
                          (return (cons :list (nreverse items))))
                        (let ((item (read-one)))
                          (unless (eq item :eof) (push item items))))))
                   ((char= ch #\)) (incf pos) :close)
                   ((char= ch #\") (list :str (read-string)))
                   ((member ch '(#\' #\` #\,) :test #'char=)
                    (incf pos)
                    (when (and (char= ch #\,) (< pos len) (member (char text pos) '(#\@ #\.) :test #'char=))
                      (incf pos))
                    (list :quote (read-one)))
                   ((char= ch #\#)
                    (incf pos)
                    (when (< pos len)
                      (let ((nxt (char text pos)))
                        (cond
                          ((char= nxt #\\)
                           (incf pos)
                           (when (< pos len)
                             (if (delim-p (char text pos))
                                 (incf pos)
                                 (read-atom)))
                           (list :char))
                          ((char= nxt #\')
                           (incf pos)
                           (list :fn-ref (read-one)))
                          ((member nxt '(#\+ #\- #\P #\p #\.) :test #'char=)
                           (incf pos)
                           (let ((feat (read-one)))
                             (declare (ignore feat))
                             (read-one)))
                          ((char= nxt #\:) (incf pos) (read-atom))
                          ((char= nxt #\") (list :str (read-string)))
                          ((digit-char-p nxt)
                           (loop while (and (< pos len) (digit-char-p (char text pos))) do (incf pos))
                           (when (< pos len) (incf pos))
                           (read-one))
                          (t (list :dispatch (read-one)))))))
                   (t (read-atom))))))
      (loop for f = (read-one)
            until (eq f :eof)
            do (unless (eq f :close) (push f forms)))
      (nreverse forms))))

(defun %sym-name (node)
  (when (and (consp node) (eq (first node) :sym))
    (let* ((raw (second node))
           (colon (position #\: raw :from-end t)))
      (if colon (subseq raw (1+ colon)) raw))))

(defun %sym-raw (node)
  (when (and (consp node) (eq (first node) :sym))
    (second node)))

(defun %kw-name (node)
  (when (and (consp node) (eq (first node) :kw))
    (second node)))

(defun %str-val (node)
  (when (and (consp node) (eq (first node) :str))
    (second node)))

(defun %list-items (node)
  (when (and (consp node) (eq (first node) :list))
    (rest node)))

(defun %docstring-child-node (items)
  "Return the docstring AST node of a definition form ITEMS, if one is present."
  (when items
    (let ((head (%sym-name (first items))))
      (cond
        ((and (member head '("DEFUN" "DEFMACRO" "DEFMACRO!" "DEFMACRO/G!"
                             "DEF-FN" "DEF-HTML" "DEF-HANDLER" "DEF-PROTECTED-HANDLER"
                             "DEF-EXCEPTION-HANDLER" "DEF-TWEEN" "DEF-REQUEST-METHOD")
                      :test #'string=)
              (>= (length items) 5)
              (%str-val (fourth items)))
         (fourth items))
        ((and (member head '("DEFPARAMETER" "DEFVAR" "DEFCONSTANT" "DEF-CONST") :test #'string=)
              (= (length items) 4)
              (%str-val (fourth items)))
         (fourth items))
        ((and (string= head "DEFINE")
              (>= (length items) 4)
              (%list-items (second items))
              (%str-val (third items)))
         (third items))
        (t nil)))))

(defun %walk-ast (node fn &key skip-unit-ints skip-docstrings)
  (funcall fn node)
  (cond
    ((and (consp node) (eq (first node) :list))
     (let* ((items (rest node))
            (unit-form-p (and skip-unit-ints items
                              (member (%sym-name (first items)) '("BYTES" "SECONDS" "MS") :test #'string=)))
            (doc-node (and skip-docstrings (%docstring-child-node items))))
       (unless unit-form-p
         (dolist (child items)
           (unless (eq child doc-node)
             (%walk-ast child fn :skip-unit-ints skip-unit-ints :skip-docstrings skip-docstrings))))))
    ((and (consp node) (member (first node) '(:quote :fn-ref :dispatch) :test #'eq))
     (%walk-ast (second node) fn :skip-unit-ints skip-unit-ints :skip-docstrings skip-docstrings))))

(defun %ends-with-p (str suffix)
  (let ((sl (length str)) (sufl (length suffix)))
    (and (>= sl sufl) (string= str suffix :start1 (- sl sufl)))))

(defun %starts-with-p (str prefix)
  (let ((sl (length str)) (pl (length prefix)))
    (and (>= sl pl) (string= str prefix :end1 pl))))

;;; 2. Live SBCL Package & Export Surface Audits (Gates 1-5) ------------------

(defparameter *workspace-public-packages*
  '("EFFECT" "EFFECT-BUDGET" "EFFECT-TOKIO" "EFFECT-RAYON"
    "EFFECT-TRACING" "EFFECT-OTEL" "EFFECT-SERVER" "EFFECT-RING"
    "EFFECT-HTML" "EFFECT-SQL" "EFFECT-SERVER-IDENTITY" "EFFECT-SERVER-WEB" "EFFECT-CMS"
    "MER" "MER-DB" "MER-HTML" "MER-I18N" "MER-VITE" "MER-CLI" "MER-TESTING"
    "MER/DSL"))

(defparameter *dsl-max-macros* 35
  "Hard structural ceiling on macros exported by #:mer/dsl (prevents Grammar Explosion).")

(defparameter *dsl-max-exports* 180
  "Hard structural ceiling on total symbols exported by #:mer/dsl (prevents kitchen-sink bloat).")

(defun %discover-library-packages (lib-files)
  "Combine known core public packages with every public `(defpackage ...)` discovered
   across LIB-FILES (so future library packages in `cl/`, `packages/`, or `--lib-dir`
   are automatically audited without editing `trivium-gate.lisp`)."
  (let ((names (copy-list *workspace-public-packages*)))
    (dolist (file lib-files)
      (dolist (top (%read-forms file))
        (let* ((items (%list-items top))
               (head  (and items (%sym-name (first items)))))
          (when (and (string= head "DEFPACKAGE") (>= (length items) 2))
            (let* ((pnode (second items))
                   (raw   (or (%sym-name pnode) (%str-val pnode))))
              (when (and raw
                         (not (%ends-with-p raw "-INTERNAL"))
                         (not (%ends-with-p raw "-TESTS"))
                         (not (member raw '("MANDRILL-FFI" "TRIVIUM-GATE" "CL-USER" "COMMON-LISP-USER")
                                      :test #'string=)))
                (pushnew (string-upcase raw) names :test #'string=)))))))
    names))

(defun %check-package-equivocations (public-packages)
  "Gate 5: ZERO cross-package same-name distinct symbols (Fallacy of Equivocation)."
  (let ((by-name (make-hash-table :test 'equal)))
    (dolist (pname public-packages)
      (let ((pkg (find-package pname)))
        (when pkg
          (do-external-symbols (sym pkg)
            (pushnew (cons sym pname) (gethash (symbol-name sym) by-name) :key #'car :test #'eq)))))
    (maphash
     (lambda (name entries)
       (when (> (length entries) 1)
         (record-violation
          :equivocation name
          (format nil "Exported as ~D distinct symbols across ~{~A~^, ~}"
                  (length entries)
                  (mapcar (lambda (e) (format nil "~A:~A" (package-name (symbol-package (car e))) (symbol-name (car e))))
                          entries)))))
     by-name)))

(defun %check-package-grammar-explosion (public-packages all-consumer-files)
  "Gates 1-5: Zero -AUTO/-RAW/MAKE-* sprawl, zero verb-family/builder-chain/mutable-bag explosion,
   zero duplicate subsystem packages, strict #:mer/dsl export & macro budgets, zero orphan exports."
  ;; Collect every symbol name referenced across tests & consumer apps for orphan auditing
  (let ((used-syms (make-hash-table :test 'equal)))
    (dolist (f all-consumer-files)
      (dolist (top (%read-forms f))
        (%walk-ast top (lambda (n)
                         (let ((sn (%sym-name n)))
                           (when sn (setf (gethash sn used-syms) t)))))))

    ;; 1. Per-package structural audits across ALL discovered public library packages
    (dolist (pname public-packages)
      (let ((pkg (find-package pname)))
        (when pkg
          (let ((exports (make-hash-table :test 'equal))
                (macros  (make-hash-table :test 'equal)))
            (do-external-symbols (sym pkg)
              (let ((name (symbol-name sym)))
                (setf (gethash name exports) sym)
                (when (macro-function sym)
                  (setf (gethash name macros) sym))))
            (maphash
             (lambda (name sym)
               (declare (ignore sym))
               (let ((fq (format nil "~A:~A" pname name)))
                 ;; (a) Zero `-AUTO` suffix synonyms anywhere
                 (when (%ends-with-p name "-AUTO")
                   (record-violation :synonym-auto fq
                                     "Redundant -AUTO variant (push sizing inside base op and delete -AUTO)"))
                 ;; (b) Zero `FOO-RAW` when `FOO` also exists (except nominal unwrappers `*-HANDLE-RAW`)
                 (when (and (%ends-with-p name "-RAW")
                            (not (%ends-with-p name "-HANDLE-RAW"))
                            (gethash (subseq name 0 (- (length name) 4)) exports))
                   (record-violation :synonym-raw fq
                                     (format nil "Competes with ~A:~A (unify into ONE canonical op)"
                                             pname (subseq name 0 (- (length name) 4)))))
                 ;; (c) Dual `MAKE-*` exported beside a keyword builder macro (exact OR stripped `-SPEC`/`-CONFIG`/`-OPTIONS`)
                 (when (%starts-with-p name "MAKE-")
                   (let* ((base (subseq name 5))
                          (candidates
                            (remove-duplicates
                             (remove nil
                                     (list base
                                           (when (%ends-with-p base "-SPEC")    (subseq base 0 (- (length base) 5)))
                                           (when (%ends-with-p base "-CONFIG")  (subseq base 0 (- (length base) 7)))
                                           (when (%ends-with-p base "-OPTIONS") (subseq base 0 (- (length base) 8)))
                                           (when (%starts-with-p base "MER-")   (subseq base 4))
                                           (when (%starts-with-p base "CMS-")   (subseq base 4))
                                           (when (%starts-with-p base "OTEL-")  (subseq base 5))
                                           (when (string= base "URL-OPTIONS") "URL-OPTS")
                                           (when (string= base "OTEL-SPAN-OPTIONS") "SPAN-OPTS")
                                           (when (string= base "VIEW-CONFIG") "VIEW-SPEC")
                                           (when (string= base "MER-ROUTER-STATE") "ROUTER-STATE")
                                           (when (string= base "MER-REQUEST") "REQ")
                                           (when (string= base "MER-RESPONSE") "RESP")
                                           (when (string= base "MER-SETTINGS") "SETTINGS-SPEC")
                                           (when (string= base "MER-DB-CONFIG") "DB-CONFIG")
                                           (when (string= base "HTTP-CLIENT-REQUEST") "HTTP-REQUEST")
                                           (when (string= base "CMS-RESOURCE-SPEC") "CMS-RESOURCE")
                                           (when (string= base "MER-ENCRYPTED-SESSION-FACTORY") "SESSION-FACTORY")))
                             :test #'string=)))
                     (dolist (cand candidates)
                       (when (gethash cand macros)
                         (record-violation :dual-constructor fq
                                           (format nil "Dual positional constructor beside keyword macro ~A:~A"
                                                   pname cand))
                         (return)))))
                 ;; (d) Procedural builder verb chains (`ROUTER-WITH-*`, `POLICY-WITH-*`, `OTEL-SPAN-OPTIONS-{INTERNAL,SERVER,CLIENT}`)
                 (when (or (%starts-with-p name "ROUTER-WITH-")
                           (%starts-with-p name "POLICY-WITH-")
                           (member name '("OTEL-SPAN-OPTIONS-INTERNAL" "OTEL-SPAN-OPTIONS-SERVER" "OTEL-SPAN-OPTIONS-CLIENT")
                                   :test #'string=))
                   (record-violation :builder-chain-sprawl fq
                                     "Procedural builder verb chain (use ONE flat immutable data spec)"))
                 ;; (e) Context-specific param verb family explosion & duplicated wrappers
                 (when (or (%ends-with-p name "-PARAM-OR")
                           (%starts-with-p name "REQUIRE-POS-")
                           (and (%starts-with-p name "REQUIRE-") (%ends-with-p name "-PARAM"))
                           (member name '("FORM-PARAM" "BODY-I64" "BODY-BOOL" "QUERY-I64" "MATCH-I64"
                                          "PARAMS2" "PARAMS3" "PARAMS4" "PARAMS5"
                                          "RAYON-HASH-BATCH" "TEST-CALL-EFFECT"
                                          "CONFIG-ENV-GET" "CONFIG-ENV-REQUIRED" "CONFIG-ENV-I64" "CONFIG-ENV-BOOL"
                                          "TOKIO-NOW-NS" "TOKIO-UTC-MS" "TOKIO-SLEEP" "TOKIO-SLEEP-MS"
                                          "TOKIO-SLEEP-UNTIL" "TOKIO-TIMEOUT" "TOKIO-TIMEOUT-FAIL" "TOKIO-TIMEOUT-AT"
                                          "TOKIO-RETRY" "TOKIO-REPEAT"
                                          "D19-HANDLE-SIGNUP" "D19-HANDLE-LOGIN" "D19-HANDLE-LOGOUT"
                                          "D19-HANDLE-ME" "D19-HANDLE-CSRF"
                                          "IDENTITY-SESSION-FLASH-PUSH" "IDENTITY-SESSION-FLASH-POP"
                                          "IDENTITY-SESSION-FLASH-PEEK"
                                          "MVCC-TWEEN-DEFAULT" "CMS-DECODE-CAPABILITY-EVENT")
                                   :test #'string=)
                           (and (string= pname "EFFECT-HTML") (%starts-with-p name "LOCALIZED-"))
                           (and (string= pname "EFFECT-SERVER-WEB") (%starts-with-p name "CATALOG-WRITE-HTML-SINK"))
                           (and (string= pname "EFFECT-SERVER-WEB") (%starts-with-p name "I18N-WRITE-HTML-SINK")))
                   (record-violation :verb-family-explosion fq
                                     "Context-specific verb explosion or duplicate wrapper (use ONE immutable data shape + pure fn)"))
                 ;; (f) Mutable per-request side-effect setters (`SET-STATUS!`, `SET-HEADER!`, etc.)
                 (when (member name '("SET-STATUS!" "SET-HEADER!" "SET-HEADERS!"
                                      "REQUEST-SET-STATUS!" "REQUEST-SET-HEADER!"
                                      "BEFORE-RENDER-SET!" "REQ-ATTR!" "REQ-ATTRS!")
                               :test #'string=)
                   (record-violation :mutable-context-bag fq
                                     "Mutable request-bag side-effect setter (return immutable Response/data value instead)"))
                 ;; (g) Lowercase HTTP-* error wrappers duplicating MerError ADTs
                 (when (member name '("HTTP-BAD-REQUEST" "HTTP-UNAUTHORIZED" "HTTP-FORBIDDEN"
                                      "HTTP-NOT-FOUND" "HTTP-CONFLICT" "HTTP-UNSUPPORTED-MEDIA-TYPE"
                                      "MVCC-CONFLICT-ERROR" "COMMIT-OUTCOME-UNKNOWN-ERROR")
                               :test #'string=)
                   (record-violation :error-synonym fq
                                     "Lowercase error synonym duplicating MerError ADT constructor"))
                 ;; (h) `effect-budget:kb`/`mb` duplicating `effect:bytes`
                 (when (and (string= pname "EFFECT-BUDGET") (member name '("KB" "MB") :test #'string=))
                   (record-violation :unit-synonym fq "Duplicates `effect:bytes` compile-time unit"))
                 ;; (i) Legacy `DEF-VIEW` / `CSP-NONCE-META` / retired pre-Ring MER response & request verbs
                 (when (or (member name '("DEF-VIEW" "CSP-NONCE-META"
                                          "MER-LIFT" "HTML-OK" "HTML-STATUS" "TEXT-OK"
                                          "REDIRECT-RESPONSE" "RENDER-JSON" "RENDER-DATASTAR-SSE"
                                          "STREAM-SUSPENSE-RESPONSE" "WITH-HEADER" "WITH-HEADERS" "WITH-STATUS"
                                          "MER-RESPONSE" "RESPONSE-OK" "RESPONSE-TEXT" "RESPONSE-HTML"
                                          "RESPONSE-JSON" "RESPONSE-REDIRECT" "RESPONSE-ALREADY-STREAMED")
                                   :test #'string=)
                           (and (member pname '("MER" "MER/DSL") :test #'string=)
                                (member name '("RESP" "MERRESPONSE" "REQ-ID" "REQ-PATH" "REQ-CONTEXT"
                                               "REQ-CSP-NONCE" "MATCH-PARAM" "QUERY-PARAM")
                                        :test #'string=)))
                   (record-violation :legacy-synonym fq "Superseded legacy form (use canonical cl/effect_ring keywordized maps & get/assoc)"))
                 ;; (j) Schedule procedural verbs beside `SCHEDULE-SPEC`
                 (when (and (string= pname "EFFECT")
                            (member name '("SCHEDULE-RECURS" "SCHEDULE-ONCE" "SCHEDULE-FOREVER"
                                           "SCHEDULE-SPACED" "SCHEDULE-EXPONENTIAL" "SCHEDULE-UP-TO"
                                           "SCHEDULE-WHILE-INPUT" "SCHEDULE-JITTERED" "EFF-RETRY-WHILE")
                                    :test #'string=))
                   (record-violation :builder-chain-sprawl fq
                                     "Procedural schedule verb beside data-driven `eff:schedule-spec`"))
                 ;; (k) Deleted verb-heavy OTel family (use canonical `with-span`, `log!`, and `metric!`)
                 (when (member name '("OTEL-SPAN-INFO" "OTEL-SPAN-WARN" "OTEL-SPAN-ERROR"
                                      "WITH-OTEL-SPAN-IN" "WITH-CHILD-OTEL-SPAN"
                                      "WITH-SERVER-OTEL-SPAN" "WITH-CLIENT-OTEL-SPAN"
                                      "OTEL-TRACE" "OTEL-DEBUG" "OTEL-INFO" "OTEL-WARN" "OTEL-ERROR"
                                      "OTEL-RECORD-COUNTER" "OTEL-RECORD-LATENCY-MS")
                               :test #'string=)
                   (record-violation :legacy-synonym fq
                                     "Deleted verb-heavy OTel form (use canonical with-span, log!, and metric!)"))))
             exports)))))

    ;; 2. Duplicate subsystem package check (`effect-tracing` duplicates `effect-otel`)
    (when (find-package "EFFECT-TRACING")
      (let ((cnt 0))
        (do-external-symbols (s (find-package "EFFECT-TRACING"))
          (declare (ignore s))
          (incf cnt))
        (when (> cnt 0)
          (record-violation :duplicate-package "cl/effect_tracing/"
                            (format nil "#:effect-tracing exports ~D symbols duplicating #:effect-otel (merge into #:effect-otel)" cnt)))))

    ;; 3. Strict Layer 4 `#:mer/dsl` Firewall, Budgets, & Zero Orphans
    (let ((dsl (find-package "MER/DSL")))
      (when dsl
        (let ((total-exports 0)
              (macro-count   0))
          (do-external-symbols (sym dsl)
            (incf total-exports)
            (let ((name (symbol-name sym))
                  (is-macro (not (null (macro-function sym)))))
              (when is-macro (incf macro-count))
              ;; Strict Layer 4 firewall
              (when (or (%starts-with-p name "MAKE-")
                        (%starts-with-p name "ROUTER-WITH-")
                        (%starts-with-p name "POLICY-WITH-")
                        (%starts-with-p name "LOCALIZED-")
                        (%starts-with-p name "OTEL-")
                        (member name '("REQUEST-RENDERER-GLOBAL" "ROUTE-PATH" "ROUTE-URL"
                                       "STATIC-HREF" "RENDER-SUSPENSE" "DEF-SUSPENSE-PAGE"
                                       "EXEC-QUERY" "EXEC-QUERY-ONE" "EXEC-QUERY-OPTIONAL" "EXEC-STATEMENT"
                                       "SESSION-FLASH" "SESSION-POP-FLASH" "REQUEST-SESSION" "REQUEST-DBSESSION"
                                       "MVCC-TWEEN" "MVCC-TWEEN-FROM-REQUEST" "RENDER-SSE-PATCH" "RENDER-SSE-SIGNALS"
                                       "CSRF-FOR" "DB-EXEC-OR-404" "ACL-LINEAGE-PERMITS?" "CHECK-LIFT"
                                       "INTO-SUSPENSE-EFFECT" "LOCALE-SOURCE" "RESOLVE-LOCALE-SOURCE"
                                       "RESPONSE-ALREADY-STREAMED" "FIRST-SET-COOKIE-PAIR")
                                :test #'string=))
                (record-violation :dsl-firewall (format nil "MER/DSL:~A" name)
                                  "Second-Imposition plumbing or duplicate leaked into Layer 4 #:mer/dsl"))
              ;; Zero orphan macros OR unused exported functions in #:mer/dsl
              (when (and is-macro (not (gethash name used-syms)))
                (record-violation :orphan-dsl-macro (format nil "MER/DSL:~A" name)
                                  "Exported macro in #:mer/dsl has 0 uses in cl/tests/ or examples_cl/"))
              (when (and (not is-macro) (fboundp sym) (not (gethash name used-syms)))
                (record-violation :orphan-dsl-fn (format nil "MER/DSL:~A" name)
                                  "Exported function in #:mer/dsl has 0 uses in cl/tests/ or examples_cl/"))))
          (when (> macro-count *dsl-max-macros*)
            (record-violation :macro-budget-exceeded "MER/DSL"
                              (format nil "#:mer/dsl exports ~D macros (strict ceiling: ~D; prefer data + pure functions)"
                                      macro-count *dsl-max-macros*)))
          (when (> total-exports *dsl-max-exports*)
            (record-violation :dsl-symbol-budget-exceeded "MER/DSL"
                              (format nil "#:mer/dsl exports ~D symbols (strict ceiling: ~D; keep Layer 4 concise & univocal)"
                                      total-exports *dsl-max-exports*))))))))

;;; 3. Strict Macro Hygiene & Library AST Audits Across `cl/` (Gates 4, 8, 11, 13)

(defparameter *forbidden-magic-ints*
  '(60 256 512 1024 2048 3000 4096 8192 16384 32768 65536 1048576))

(defparameter *hardcoded-internal-prefixes*
  '("/identity/" "/orders" "/pickup/" "/dashboard/" "/admin/" "/wiki/" "/health" "/ready" "/live" "/metrics"))

(defparameter *raw-html-fragments*
  '("<div" "<span" "<p>" "<p " "<script" "<a " "<ul" "<li" "</body>" "</html>"))

(defun %none-match-depth (mnode)
  (let ((mi (%list-items mnode)))
    (if (and mi (string= (%sym-name (first mi)) "MATCH"))
        (let ((best 0))
          (dolist (arm (cddr mi) best)
            (let* ((ai (%list-items arm))
                   (pat (and ai (%list-items (first ai)))))
              (when (and pat (string= (%sym-name (first pat)) "NONE"))
                (dolist (b (rest ai))
                  (let ((d (1+ (%none-match-depth b))))
                    (when (> d best) (setf best d))))))))
        0)))

(defun %check-macro-hygiene-list-node (items rel &key allow-raw-gensym allow-large-case)
  "Shared macro-hygiene & anti-grammar-explosion AST check enforced on BOTH
   core libraries (`cl/`, `packages/`) AND all consumer apps (`examples_cl/` + any future dir)."
  (let ((head (%sym-name (first items))))
    ;; Zero custom read macros
    (when (member head '("SET-DISPATCH-MACRO-CHARACTER" "SET-MACRO-CHARACTER") :test #'string=)
      (record-violation :custom-read-macro rel
                        (format nil "Forbidden custom read macro installer `~A`" head)))
    ;; Macro hygiene: zero &optional+&key, zero cl:eval, zero manual gensym in plain defmacro
    (when (member head '("DEFMACRO" "DEFMACRO!" "DEFMACRO/G!") :test #'string=)
      (let ((mname (%sym-name (second items)))
            (ll    (third items))
            (has-opt nil) (has-key nil) (has-eval nil) (has-gensym nil))
        (%walk-ast ll (lambda (n)
                        (let ((sn (%sym-name n)))
                          (when (string= sn "&OPTIONAL") (setf has-opt t))
                          (when (string= sn "&KEY") (setf has-key t)))))
        (dolist (bform (cdddr items))
          (%walk-ast bform (lambda (n)
                             (let ((bi (%list-items n)))
                               (when bi
                                 (let ((bh (%sym-name (first bi))))
                                   (when (string= bh "EVAL")   (setf has-eval t))
                                   (when (string= bh "GENSYM") (setf has-gensym t))))))))
        (when (and has-opt has-key)
          (record-violation :macro-amphiboly rel
                            (format nil "Macro ~A mixes &optional and &key" mname)))
        (when has-eval
          (record-violation :macro-eval rel
                            (format nil "Macro ~A calls cl:eval during macroexpansion" mname)))
        (when (and (string= head "DEFMACRO") has-gensym (not allow-raw-gensym))
          (record-violation :raw-defmacro-gensym rel
                            (format nil "Macro ~A uses raw defmacro + manual gensym (use effect-internal:defmacro!)" mname)))))
    ;; Zero multi-keyword synonym arms `((:k1 :k2) ...)` AND mega-macro option bloat (>14 opts)
    (when (member head '("CASE" "ECASE") :test #'string=)
      (let ((kw-arm-count 0))
        (dolist (clause (cddr items))
          (let ((citems (%list-items clause)))
            (when citems
              (let ((key-node (first citems)))
                (when (%kw-name key-node) (incf kw-arm-count))
                (let ((key-list (%list-items key-node)))
                  (when (and key-list (>= (length key-list) 2) (every #'%kw-name key-list))
                    (let ((kws (mapcar #'%kw-name key-list)))
                      (unless (or (subsetp kws '(":TRUE" ":FALSE") :test #'string=)
                                  (subsetp kws '(":GET" ":POST" ":PUT" ":PATCH" ":DELETE" ":HEAD" ":OPTIONS" ":ANY") :test #'string=)
                                  (subsetp kws '(":BEFORE" ":AFTER" ":PRECONDITIONS" ":ON-EXIT" ":POST-DECODE" ":ON-ERROR") :test #'string=)
                                  (subsetp kws '(":NOT-FOUND" ":FORBIDDEN" ":UNAUTHORIZED" ":BAD-REQUEST" ":CONFLICT" ":GENERAL") :test #'string=)
                                  (subsetp kws '(":TEXT" ":INTEGER" ":REAL" ":BLOB") :test #'string=))
                        (record-violation :keyword-synonym rel
                                          (format nil "Multi-keyword alias clause ~{~A~^ / ~} in ~A" kws head))))))))))
        (when (and (> kw-arm-count 14) (not allow-large-case))
          (record-violation :mega-macro-bloat rel
                            (format nil "Option dispatch has ~D keyword clauses (max 14 — avoid bloated mega-macros)" kw-arm-count)))))))

(defun %check-cl-libraries (public-packages cl-lib-files all-test-files all-app-files)
  "Enforce extreme Trivium + Clojure Data/FP + LOL rules across ALL shared library packages
   (`cl/`, `packages/`, or `--lib-dir`), PLUS all test files."
  (let ((helper-defs (make-hash-table :test 'equal))
        (all-consumer-syms (make-hash-table :test 'equal)))
    ;; Collect symbol usages across all non-package workspace CL files for cross-package macro audit
    (dolist (f (append cl-lib-files all-test-files all-app-files))
      (unless (string-equal (pathname-name f) "package")
        (dolist (top (%read-forms f))
          (%walk-ast top (lambda (n)
                           (let ((sn (%sym-name n)))
                             (when sn (pushnew (%rel-path f) (gethash sn all-consumer-syms) :test #'string=))))))))

    ;; Zero orphan exported macros in ANY public library package (only when auditing library files!)
    (when cl-lib-files
      (dolist (pname public-packages)
        (unless (string= pname "MER/DSL")
          (let ((pkg (find-package pname)))
            (when pkg
              (do-external-symbols (sym pkg)
                (when (and (macro-function sym) (eq (symbol-package sym) pkg))
                  (let* ((name (symbol-name sym))
                         (files (gethash name all-consumer-syms)))
                    ;; Must appear in at least 2 distinct files (its definition + >=1 caller!)
                    (when (<= (length files) 1)
                      (record-violation :orphan-cl-macro (format nil "~A:~A" pname name)
                                        "Exported macro in library package has 0 call sites outside its own defining file"))))))))))

    ;; Audit every library file with the SAME strictness as consumer applications
    (dolist (file cl-lib-files)
      (let* ((rel             (%rel-path file))
             (text            (%read-file-text file))
             (forms           (%read-forms file))
             (is-ffi          (not (null (search "cl/mandrill_ffi/" rel))))
             (is-host-bridge  (or is-ffi
                                  (string= rel "cl/bootstrap.lisp")
                                  (string= rel "cl/effect/runtime-ffi.lisp")
                                  (string= rel "cl/effect/trampoline.lisp")))
             (is-foundry      (not (null (search "macro-foundry.lisp" rel))))
             (is-configurator (or (search "configurator.lisp" rel) (search "budget.lisp" rel)))
             (is-mer          (not (null (search "cl/mer/" rel))))
             (is-html-core    (not (null (search "cl/effect_html/" rel)))))
        ;; Hand-concatenated JSON strings forbidden everywhere
        (when (search "(format nil \"{\\\"" text)
          (record-violation :hand-built-json rel "Hand-concatenated JSON via `(format nil \"{\\\"...\"` inside library"))

        (dolist (top forms)
          (let* ((top-items (%list-items top))
                 (top-head  (and top-items (%sym-name (first top-items))))
                 (in-eval-when (string= top-head "EVAL-WHEN")))
            ;; 1. Ambient mutable runtime globals forbidden outside compile-time `eval-when` registries
            (when (and (member top-head '("DEFPARAMETER" "DEFVAR") :test #'string=)
                       (not is-host-bridge))
              (record-violation :ambient-global-cl rel
                                (format nil "Top-level mutable `(~A ~A ...)` outside compile-time registry in `cl/`"
                                        top-head (%sym-name (second top-items)))))
            ;; 2. Track duplicate internal helper definitions (`%foo`) across library files
            (when (and (member top-head '("DEFUN" "DEF-FN") :test #'string=)
                       (>= (length top-items) 2))
              (let ((hname (%sym-name (second top-items))))
                (when (and hname (%starts-with-p hname "%") (> (length hname) 5))
                  (pushnew rel (gethash hname helper-defs) :test #'string=))))

            ;; Deep AST walk across every library form (skipping docstrings and unit forms)
            (%walk-ast
             top
             (lambda (node)
               (cond
                 ;; 3. Bare magic integers forbidden (except named `defconstant`/`def-const` & FFI/foundry)
                 ((and (consp node) (eq (first node) :int)
                       (not is-ffi) (not is-foundry)
                       (not (member top-head '("DEFCONSTANT" "DEF-CONST") :test #'string=))
                       (member (second node) *forbidden-magic-ints* :test #'=))
                  (record-violation :magic-number-cl rel
                                    (format nil "Bare magic integer ~D in `cl/` (derive from budget/config or use `(bytes ...)`/`(seconds ...)`/`(ms ...)`)"
                                            (second node))))
                 ;; 4. Raw HTML tag strings forbidden outside `cl/effect_html/`
                 ((and (%str-val node) (not is-html-core) (not is-ffi))
                  (let ((sv (%str-val node)))
                    (when (some (lambda (frag) (search frag sv :test #'char-equal)) *raw-html-fragments*)
                      (record-violation :hardcoded-html-cl rel
                                        (format nil "Raw HTML fragment ~S outside `cl/effect_html/`" sv)))))
                 ((%list-items node)
                  (let* ((items (%list-items node))
                         (head  (%sym-name (first items)))
                         (raw   (%sym-raw (first items))))
                    ;; 5-8. Shared macro hygiene & anti-bloat checks
                    (%check-macro-hygiene-list-node
                     items rel
                     :allow-raw-gensym (or is-foundry is-ffi)
                     :allow-large-case (or is-configurator is-foundry))
                    ;; 6. Layer 3 (`cl/mer/`) must stand on Layer 2 (`cl/effect*`), NOT bypass straight into Layer 1 `mandrill-ffi:`
                    (when (and is-mer raw
                               (or (%starts-with-p raw "MANDRILL-FFI:") (%starts-with-p raw "FFI:")))
                      (record-violation :layer-violation-mer-ffi rel
                                        (format nil "Direct Layer-1 FFI call `~A` inside Layer-3 `cl/mer/` (route through `cl/effect*`)" raw)))
                    ;; 9. Zero >=3-deep nested `((None) (match ...))` staircases
                    (when (and (string= head "MATCH") (>= (%none-match-depth node) 3))
                      (record-violation :match-staircase rel
                                        "Nested (match ... ((None) (match ...))) staircase >= 3 deep (use cond-some)"))
                    ;; 10. Zero `(when-html (match ...))`
                    (when (and (string= head "WHEN-HTML")
                               (>= (length items) 2)
                               (let ((c (%list-items (second items))))
                                 (and c (string= (%sym-name (first c)) "MATCH"))))
                      (record-violation :when-html-match rel
                                        "`(when-html (match ...))` workaround in `cl/` (use native `match` in HTML)"))
                    ;; 11. Zero trailing literal `0` capacity passed to sized wrappers outside `mandrill_ffi/`
                    (when (and (not is-ffi)
                               (member head '("IDENTITY-ADD-ROLE-CLAIM-RAW" "JSON-ENCODE-STRING"
                                              "RENDER-HTML-TO-STRING" "WITH-HTML-SINK")
                                       :test #'string=)
                               (some (lambda (arg) (and (consp arg) (eq (first arg) :int) (= (second arg) 0)))
                                     (rest items)))
                      (record-violation :trailing-zero-capacity rel
                                        (format nil "Passes raw `0` buffer capacity to `~A`" head)))
                    ;; 12. Flag `defparameter`/`defvar` inside non-eval-when blocks in `cl/`
                    (when (and (not in-eval-when) (not is-host-bridge)
                               (member head '("DEFPARAMETER" "DEFVAR") :test #'string=)
                               (not (eq node top)))
                      (record-violation :ambient-global-cl rel
                                        (format nil "Mutable `(~A ...)` outside compile-time registry in `cl/`" head)))))))
             :skip-unit-ints t
             :skip-docstrings t)))))

    ;; 13. Flag copy-pasted internal helper functions defined across >= 2 library files
    (maphash
     (lambda (hname files)
       (when (>= (length files) 2)
         (record-violation :duplicate-cl-helper hname
                           (format nil "Internal helper `~A` copy-pasted across ~D files: ~{~A~^, ~}"
                                   hname (length files) files))))
     helper-defs)

    ;; 14. Audit all test files (`cl/tests/`, `*/tests/`, `smoke-test.lisp`, `build.lisp`)
    (dolist (tfile all-test-files)
      (let ((rel (%rel-path tfile)))
        (unless (or (search "/negative/" rel)
                    (search "trivium-gate.lisp" rel))
          (let ((text (%read-file-text tfile)))
            (when (search "(format nil \"{\\\"" text)
              (record-violation :hand-built-json rel "Hand-concatenated JSON in test/build file"))
            (when (search "run-editorial-smoke" text)
              (record-violation :legacy-alias rel "Legacy alias `run-editorial-smoke`"))
            (when (search "%extract-json-" text)
              (record-violation :hand-rolled-json-scraper rel "Hand-rolled string-scraping JSON extractor (use typed JSON parser)"))))))))

;;; 4. Extreme Strictness on ALL Consumer Apps & Future Project Directories ----
;;; (Applies identically to `examples_cl/` AND any future project directory!)

(defun %count-direct-children-matching (items pred)
  (count-if pred items))

(defun %check-consumer-apps (app-files)
  (dolist (file app-files)
    (let* ((rel   (%rel-path file))
           (forms (%read-forms file))
           (total-nodes 0)
           (plumbing-nodes 0))
      (dolist (top forms)
        (let* ((top-items (%list-items top))
               (top-head  (and top-items (%sym-name (first top-items))))
               (in-def-app (string= top-head "DEF-APP"))
               (in-route-table (member top-head '("DEF-APP" "DEF-MODULE" "DEF-ROUTES") :test #'string=))
               (in-vite    (string= top-head "DEF-VITE-MANIFEST")))
          (when top-head
            ;; 0. Static package export audit on ANY consumer project's `(defpackage ...)`
            (when (string= top-head "DEFPACKAGE")
              (dolist (clause (cddr top-items))
                (let ((ci (%list-items clause)))
                  (when (and ci (string= (or (%kw-name (first ci)) "") ":EXPORT"))
                    (dolist (enode (rest ci))
                      (let ((ename (or (%sym-name enode) (%str-val enode))))
                        (when ename
                          (let ((up (string-upcase ename)))
                            (when (%ends-with-p up "-AUTO")
                              (record-violation :synonym-auto rel (format nil "Project exports redundant -AUTO symbol `~A`" up)))
                            (when (or (%starts-with-p up "ROUTER-WITH-") (%starts-with-p up "POLICY-WITH-"))
                              (record-violation :builder-chain-sprawl rel (format nil "Project exports builder chain `~A`" up)))
                            (when (or (%ends-with-p up "-PARAM-OR")
                                      (member up '("SET-STATUS!" "SET-HEADER!" "SET-HEADERS!" "REQ-ATTR!" "REQ-ATTRS!") :test #'string=))
                              (record-violation :verb-family-explosion rel (format nil "Project exports banned verb/setter `~A`" up)))))))))))
            ;; 1. Top-level Second/Zero-Imposition walls & ambient globals
            (when (string= top-head "COALTON-TOPLEVEL")
              (record-violation :second-imposition-wall rel
                                "Raw `(coalton-toplevel ...)` wall in app/project (use def-const/def-fn/def-enum/def-record)"))
                (when (member top-head '("DEFPARAMETER" "DEFVAR") :test #'string=)
                  (record-violation :ambient-global rel
                                    (format nil "Ambient mutable global `(~A ~A ...)` in example app"
                                            top-head (%sym-name (second top-items)))))
                ;; 2. Raw def-fn exception views instead of def-exception-handler / def-handler
                (when (and (string= top-head "DEF-FN")
                           (let ((fn-name (or (%sym-name (second top-items)) "")))
                             (or (%ends-with-p fn-name "-NOT-FOUND-VIEW")
                                 (%ends-with-p fn-name "-FORBIDDEN-VIEW"))))
                  (record-violation :non-univocal-handler rel
                                    (format nil "Exception view `~A` uses raw `def-fn` instead of `def-exception-handler`"
                                            (%sym-name (second top-items)))))
                ;; 3. Handler Rule-of-2: max 1 imperative param extraction per handler
                (when (member top-head '("DEF-HANDLER" "DEF-PROTECTED-HANDLER" "DEF-EXCEPTION-HANDLER") :test #'string=)
                  (let ((bp-count 0))
                    (%walk-ast top (lambda (n)
                                     (let ((li (%list-items n)))
                                       (when (and li (member (%sym-name (first li))
                                                             '("BODY-PARAM-OR" "FORM-PARAM-OR" "QUERY-PARAM-OR" "MATCH-PARAM-OR")
                                                             :test #'string=))
                                         (incf bp-count)))))
                    (when (>= bp-count 2)
                      (record-violation :rule-of-2-body-params rel
                                        (format nil "Handler ~A calls imperative *-param-or ~D times (decode ONE Malli Schema)"
                                                (%sym-name (second top-items)) bp-count)))))
                ;; 4. Renderer Rule-of-2: max 1 renderer-global per def-renderer
                (when (string= top-head "DEF-RENDERER")
                  (let ((rg-count 0))
                    (%walk-ast top (lambda (n)
                                     (let ((li (%list-items n)))
                                       (when (and li (string= (%sym-name (first li)) "RENDERER-GLOBAL"))
                                         (incf rg-count)))))
                    (when (>= rg-count 2)
                      (record-violation :rule-of-2-renderer-globals rel
                                        (format nil "Renderer ~A calls renderer-global ~D times (decode ONE Schema / globals map)"
                                                (%sym-name (second top-items)) rg-count)))))
                ;; 5. Hand-coded path-prefix matcher wall (e.g., cafe-api-request?)
                (when (string= top-head "DEF-FN")
                  (let ((sw-count 0))
                    (%walk-ast top (lambda (n)
                                     (let ((li (%list-items n)))
                                       (when (and li (string= (%sym-name (first li)) "STR-STARTS-WITH?"))
                                         (incf sw-count)))))
                    (when (>= sw-count 3)
                      (record-violation :rule-of-2-path-matcher rel
                                        (format nil "Function ~A hand-matches ~D path prefixes (use :paths data in def-app)"
                                                (%sym-name (second top-items)) sw-count)))))
                ;; 6. `def-html` using raw Coalton `=>` constraints instead of unified `:capabilities`
                (when (string= top-head "DEF-HTML")
                  (let ((params (third top-items)))
                    (when (and (%list-items params)
                               (some (lambda (p) (string= (or (%sym-name p) "") "=>")) (%list-items params)))
                      (record-violation :non-univocal-html-caps rel
                                        (format nil "def-html `~A` uses raw Coalton `=>` constraints instead of `:capabilities`"
                                                (%sym-name (second top-items)))))))
                ;; 7. `def-app` checks: duplicate `:default-locale` / `:sql-tx-mode` / repeated `:custom` exception predicates
                (when in-def-app
                  (let ((def-loc-count 0)
                        (custom-exc-count 0))
                    (%walk-ast top (lambda (n)
                                     (when (string= (or (%kw-name n) "") ":DEFAULT-LOCALE")
                                       (incf def-loc-count))
                                     (let ((li (%list-items n)))
                                       (when (and li (string= (or (%kw-name (first li)) "") ":CUSTOM"))
                                         (incf custom-exc-count)))))
                    (when (> def-loc-count 1)
                      (record-violation :duplicate-app-config rel
                                        (format nil "def-app declares `:default-locale` ~D times (single source of truth!)" def-loc-count)))
                    (when (>= custom-exc-count 2)
                      (record-violation :repeated-exception-predicates rel
                                        (format nil "def-app repeats `:custom` exception predicates ~D times (use multi-kind `:paths`)" custom-exc-count))))))

          ;; Deep AST walk inside every consumer app / project form (skipping docstrings & unit forms)
          (%walk-ast
           top
           (lambda (node)
             (incf total-nodes)
             (cond
               ;; Magic integers (outside explicit unit expressions & named constants)
               ((and (consp node) (eq (first node) :int)
                     (not (member top-head '("DEFCONSTANT" "DEF-CONST") :test #'string=))
                     (member (second node) *forbidden-magic-ints* :test #'=))
                (record-violation :magic-number rel
                                  (format nil "Bare magic integer ~D (use compile-time units `(bytes ...)`/`(seconds ...)`/`(ms ...)`)"
                                          (second node))))
               ;; Raw HTML or JSON string literals
               ((%str-val node)
                (let ((sv (%str-val node)))
                  (when (some (lambda (frag) (search frag sv :test #'char-equal)) *raw-html-fragments*)
                    (record-violation :hardcoded-html rel
                                      (format nil "Raw HTML string literal ~S in app/project" sv)))
                  (when (and (not in-route-table) (not in-vite)
                             (some (lambda (pfx)
                                     (or (string= sv pfx) (%starts-with-p sv pfx)))
                                   *hardcoded-internal-prefixes*))
                    (record-violation :hardcoded-internal-url rel
                                      (format nil "Hardcoded internal path ~S (use compile-time-verified `url-path` / `url-for`)" sv)))))
               ((%list-items node)
                (let* ((items (%list-items node))
                       (head  (%sym-name (first items)))
                       (kw-h  (%kw-name (first items)))
                       (raw   (%sym-raw (first items))))
                  ;; Shared macro-hygiene & anti-bloat enforcement (forbids sloppy macros in future projects too!)
                  (%check-macro-hygiene-list-node items rel)
                  ;; Plumbing ratio tracking (Gate 6: Proportion of Space)
                  (when (member head '("DECLARE" "DEFINE-INSTANCE" "COALTON-TOPLEVEL"
                                       "EFF-FLAT-MAP" "EFF-FROM-OPTIONAL" "EFF-MAP-ERROR" "LISP")
                                :test #'string=)
                    (incf plumbing-nodes))
                  ;; Forbidden Zero/Second-Imposition forms
                  (when (string= head "LISP")
                    (record-violation :zero-imposition-escape rel "Raw `(lisp ...)` escape inside app/project"))
                  (when (string= head "DEFINE-INSTANCE")
                    (record-violation :second-imposition-wall rel "Manual `(define-instance ...)` inside app/project"))
                  (when (member head '("INCF" "SETF") :test #'string=)
                    (record-violation :ambient-global rel (format nil "Mutable host `~A` inside app/project" head)))
                  (when (and raw (or (%starts-with-p raw "MANDRILL-FFI:") (%starts-with-p raw "FFI:") (%starts-with-p raw "CFFI:")))
                    (record-violation :zero-imposition-escape rel (format nil "Direct FFI call `~A` inside app/project" raw)))
                  (when (and head (%starts-with-p head "HTML-SINK-"))
                    (record-violation :raw-html-sink rel
                                      (format nil "Manual `~A` call inside app/project (use declarative HTML/Suspense tree)" head)))
                  (when (string= head "SUBSTRING")
                    (record-violation :hand-rolled-string-slice rel
                                      "Manual `str:substring` inside app/project (use Malli schema or core string op)"))
                  (when (string= head "TRIM-WS")
                    (record-violation :duplicate-helper rel
                                      "Hand-rolled `trim-ws` duplicating core `eff:str-trim`"))
                  (when (string= head "IDENTITY-ADD-ROLE-CLAIM-RAW")
                    (record-violation :leaked-raw-ffi-cap rel
                                      "Calls `identity-add-role-claim-raw` (use unsized `identity-add-role-claim`)"))
                  ;; First-Imposition anti-leak checks (strictly consumer apps; Layer 2 internals exempt)
                  (when (string= head "EFF-IGNORE")
                    (record-violation :silent-error-swallow rel
                                      "Silent error-swallowing (eff-ignore ...) in app/project (use error-polymorphic observability or explicit error handling)"))
                  (when (string= head "THE")
                    (record-violation :second-imposition-type-annotation rel
                                      "Manual (the Type expr) annotation in app/project (rely on Coalton Hindley-Milner inference)"))
                  (when (member head '("WITH-OTEL-SPAN" "WITH-OTEL-SPAN-IN" "WITH-CHILD-OTEL-SPAN"
                                       "WITH-SERVER-OTEL-SPAN" "WITH-CLIENT-OTEL-SPAN"
                                       "OTEL-SPAN-INFO" "OTEL-SPAN-WARN" "OTEL-SPAN-ERROR")
                                :test #'string=)
                    (record-violation :leaky-otel-callback rel
                                      (format nil "Leaky Second-Imposition OTel form ~A in app/project (use canonical with-span, log!, and metric!)" head)))
                  (when (and head (%starts-with-p head "OTEL-"))
                    (record-violation :leaky-otel-prefix rel
                                      (format nil "Implementation-leaking `~A` in app/project (use First-Imposition `with-span`, `log!`, `metric!`, or declarative `:telemetry`)" head)))
                  (when (and (string= head "EFF-FROM-RESULT")
                             (>= (length items) 2))
                    (let* ((inner (%list-items (second items)))
                           (inner-head (and inner (%sym-name (first inner)))))
                      (when (and inner-head
                                 (member inner-head '("OTEL-CONFIG" "SPAN-OPTS" "SCHEDULER-CONFIG")
                                         :test #'string=))
                        (record-violation :leaky-builder-result rel
                                          (format nil "Redundant eff-from-result around plain config builder ~A (builders return immutable records directly)" inner-head)))))
                  ;; Retired pre-Ring MER verbs forbidden in consumer applications
                  (when (member head '("MER-LIFT" "HTML-OK" "HTML-STATUS" "TEXT-OK"
                                       "REDIRECT-RESPONSE" "RENDER-JSON" "RENDER-DATASTAR-SSE"
                                       "STREAM-SUSPENSE-RESPONSE" "WITH-HEADER" "WITH-HEADERS" "WITH-STATUS"
                                       "RESPONSE-OK" "RESPONSE-TEXT" "RESPONSE-HTML" "RESPONSE-JSON"
                                       "RESPONSE-REDIRECT" "RESPONSE-ALREADY-STREAMED"
                                       "REQ-ID" "REQ-PATH" "REQ-CONTEXT" "REQ-CSP-NONCE"
                                       "MATCH-PARAM" "QUERY-PARAM")
                                :test #'string=)
                    (record-violation :retired-mer-verb rel
                                      (format nil "Retired pre-Ring verb `~A` (use Ring bare response maps, `get`/`get-in`/`assoc-in`, and transparent `<-` lifting)" head)))
                  (when (and (string= head "WHEN-HTML")
                             (>= (length items) 2)
                             (let ((c (%list-items (second items))))
                               (and c (string= (%sym-name (first c)) "MATCH"))))
                    (record-violation :when-html-match rel
                                      "`(when-html (match ...))` workaround (use native exhaustive `match` inside `def-html`)"))
                  (when (and (string= head "MATCH") (>= (%none-match-depth node) 3))
                    (record-violation :match-staircase rel
                                      "Nested (match ... ((None) (match ...))) staircase >= 3 deep (use cond-some)"))
                  ;; String header keys in header calls instead of canonical keywords
                  (when (and (member head '("WITH-HEADER" "WITH-HEADERS" "SET-HEADER!" "SET-HEADERS!") :test #'string=)
                             (some (lambda (arg)
                                     (let ((s (%str-val arg)))
                                       (and s (or (%starts-with-p s "X-")
                                                  (string-equal s "Cache-Control")
                                                  (string-equal s "Content-Disposition")
                                                  (string-equal s "Vary")))))
                                   (rest items)))
                    (record-violation :non-univocal-header-key rel
                                      (format nil "Raw string header name in `~A` (use canonical keyword `:x-...`)" head)))
                  ;; Rung 1 Data-First UI Enforcement: >= 4 copy-pasted sibling elements -> use plain data list + `each`!
                  (when kw-h
                    (let ((a-sibs (%count-direct-children-matching
                                   (rest items)
                                   (lambda (ch) (let ((ci (%list-items ch)))
                                                  (and ci (string= (or (%kw-name (first ci)) "") ":A"))))))
                          (stat-sibs (%count-direct-children-matching
                                      (rest items)
                                      (lambda (ch) (let ((ci (%list-items ch)))
                                                     (and ci (string= (or (%kw-name (first ci)) "") ":ARTICLE")
                                                          (some (lambda (x) (equal (%str-val x) "stat-card")) ci))))))
                          (acc-sibs (%count-direct-children-matching
                                     (rest items)
                                     (lambda (ch) (let ((ci (%list-items ch)))
                                                    (and ci (string= (or (%kw-name (first ci)) "") ":UI-ACCORDION-ITEM"))))))
                          (card-form-sibs (%count-direct-children-matching
                                           (rest items)
                                           (lambda (ch) (let ((ci (%list-items ch)))
                                                          (and ci (string= (or (%kw-name (first ci)) "") ":SECTION")
                                                               (some (lambda (x)
                                                                       (let ((xi (%list-items x)))
                                                                         (and xi (string= (or (%kw-name (first xi)) "") ":FORM"))))
                                                                     ci)))))))
                      (when (>= a-sibs 5)
                        (record-violation :rung-1-copy-paste-ui rel
                                          (format nil "~D copy-pasted sibling `:a` links inside `~A` (use immutable data list + `each`)" a-sibs kw-h)))
                      (when (>= stat-sibs 4)
                        (record-violation :rung-1-copy-paste-ui rel
                                          (format nil "~D copy-pasted sibling `stat-card`s inside `~A` (use immutable data list + `each`)" stat-sibs kw-h)))
                      (when (>= acc-sibs 4)
                        (record-violation :rung-1-copy-paste-ui rel
                                          (format nil "~D copy-pasted sibling `:ui-accordion-item`s inside `~A` (use immutable data list + `each`)" acc-sibs kw-h)))
                      (when (>= card-form-sibs 4)
                        (record-violation :rung-1-copy-paste-ui rel
                                          (format nil "~D copy-pasted sibling form cards inside `~A` (use immutable data list + `each`)" card-form-sibs kw-h)))))))))
           :skip-unit-ints t
           :skip-docstrings t)))
      ;; Proportion-of-Space check (Gate 6)
      (when (and (> total-nodes 20) (> (/ plumbing-nodes total-nodes) 0.03))
        (record-violation :proportion-of-space rel
                          (format nil "Second/Zero-Imposition plumbing density ~,1F% exceeds 3.0% ceiling"
                                  (* 100.0 (/ plumbing-nodes total-nodes))))))))

;;; 5. Workspace-Wide Auto-Discovery & Classification -------------------------

(defun %ensure-dir-pathname (raw root)
  (let* ((trimmed (string-right-trim "/" raw))
         (p       (pathname (concatenate 'string trimmed "/"))))
    (if (uiop:absolute-pathname-p p)
        (or (ignore-errors (truename p)) p)
        (let ((merged (merge-pathnames p root)))
          (or (ignore-errors (truename merged)) merged)))))

(defun %parse-cli-args (argv)
  "Parse `--all`, `--root <path>`, `--dir <path>` (repeatable), and `--lib-dir <path>` (repeatable)."
  (let ((show-all nil)
        (root     *workspace-root*)
        (dirs     nil)
        (lib-dirs nil))
    (loop for rest on argv do
      (let ((arg (first rest)))
        (cond
          ((string= arg "--all") (setf show-all t))
          ((and (string= arg "--root") (second rest))
           (setf root (%ensure-dir-pathname (second rest) *workspace-root*))
           (setf rest (rest rest)))
          ((and (string= arg "--dir") (second rest))
           (push (second rest) dirs)
           (setf rest (rest rest)))
          ((and (string= arg "--lib-dir") (second rest))
           (push (second rest) lib-dirs)
           (setf rest (rest rest))))))
    (values show-all root (nreverse dirs) (nreverse lib-dirs))))

(defun %test-or-build-file-p (rel path)
  (let ((name (pathname-name path)))
    (or (search "/tests/" rel)
        (%starts-with-p rel "cl/tests/")
        (string-equal name "smoke-test")
        (string-equal name "build")
        (%ends-with-p (string-downcase name) "-test")
        (%ends-with-p (string-downcase name) "-tests"))))

(defun %lib-file-p (rel extra-lib-prefixes)
  (or (%starts-with-p rel "cl/")
      (%starts-with-p rel "packages/")
      (some (lambda (pfx) (%starts-with-p rel pfx)) extra-lib-prefixes)))

(defun %top-dir-of (rel)
  (let ((slash (position #\/ rel)))
    (if slash (subseq rel 0 (1+ slash)) "./")))

(defun %check-no-ct-files (scan-roots)
  (dolist (dir scan-roots)
    (dolist (f (%walk-files dir "ct"))
      (record-violation :legacy-ct-file (%rel-path f) "Forbidden `.ct` extension (use `.lisp`)"))))

(defun %formal-file-p (rel)
  (or (%starts-with-p rel "cl/formal/")
      (search "/formal/kernels/" rel)
      (search "/formal/models/" rel)))

(defun %check-formal-books (formal-files non-formal-lib-files app-files scan-roots)
  "Enforce ACL2 formal-verification soundness & strict boundary isolation:
   1. Zero proof cheats (`skip-proofs`, `skip-proofs-okp`, unauthorized `defttag`, or `:program` in kernels)
      across all `cl/formal/` books and `.acl2` portcullis files.
   2. Zero ACL2 leakage (`mandrill-formal-models`, `defthm`, `include-book`, `in-theory`, `encapsulate`,
      `mbe`, `skip-proofs`, `defttag`, `certify-book`) into consumer apps or non-formal CL/Coalton modules."
  ;; 1a. Audit all `.lisp` formal books
  (dolist (file formal-files)
    (let* ((rel (%rel-path file))
           (is-compat (%ends-with-p rel "kernel-compat.lisp"))
           (is-kernel (not (null (search "/formal/kernels/" rel))))
           (forms (%read-forms file)))
      (unless is-compat
        (dolist (top forms)
          (%walk-ast
           top
           (lambda (node)
             (let* ((items (%list-items node))
                    (head  (and items (%sym-name (first items)))))
               (when head
                 (when (member head '("SKIP-PROOFS" "SKIP-PROOFS-OKP" "DEFTTAG") :test #'string=)
                   (record-violation :formal-proof-cheat rel
                                     (format nil "Forbidden ACL2 proof cheat / trust tag `~A` in formal book" head))))
               (when (and is-kernel (consp node) (eq (first node) :kw)
                          (string= (second node) ":PROGRAM"))
                 (record-violation :formal-proof-cheat rel
                                   "Executable formal kernel uses `:program` mode (must be `:logic` + `:verify-guards t`)"))))
           :skip-unit-ints t
           :skip-docstrings t)))))
  ;; 1b. Audit all `.acl2` / `.lsp` formal configuration files for `:ttags` or `skip-proofs`
  (dolist (dir scan-roots)
    (dolist (ext '("acl2" "lsp"))
      (dolist (f (%walk-files dir ext))
        (let ((rel (%rel-path f)))
          (when (%formal-file-p rel)
            (let ((text (string-downcase (%read-file-text f))))
              (when (or (search "skip-proofs" text)
                        (search "defttag" text)
                        (search ":ttags" text))
                (record-violation :formal-proof-cheat rel
                                  "Forbidden `skip-proofs`, `defttag`, or `:ttags` in ACL2 certification config"))))))))
  ;; 2. Zero ACL2 leakage into non-formal CL libraries & consumer applications
  (let ((banned-acl2-forms '("DEFTHM" "DEFTHMD" "INCLUDE-BOOK" "IN-THEORY"
                             "ENCAPSULATE" "MBE" "SKIP-PROOFS" "SKIP-PROOFS-OKP"
                             "DEFTTAG" "CERTIFY-BOOK")))
    (dolist (file (append non-formal-lib-files app-files))
      (let* ((rel (%rel-path file))
             (forms (%read-forms file)))
        (dolist (top forms)
          (%walk-ast
           top
           (lambda (node)
             (let* ((items (%list-items node))
                    (head  (and items (%sym-name (first items))))
                    (raw-sym (and (consp node) (eq (first node) :sym) (second node)))
                    (raw-str (%str-val node)))
               (when (and head (member head banned-acl2-forms :test #'string=))
                 (record-violation :acl2-leakage rel
                                   (format nil "Forbidden ACL2 proof form `~A` outside `cl/formal/`" head)))
               (when (or (and raw-sym (search "MANDRILL-FORMAL-MODELS" raw-sym))
                         (and raw-str (search "MANDRILL-FORMAL-MODELS" (string-upcase raw-str))))
                 (record-violation :acl2-leakage rel
                                   "Forbidden reference to proof-only package `MANDRILL-FORMAL-MODELS` outside `cl/formal/`"))))
           :skip-unit-ints t
           :skip-docstrings t))))))

;;; 5b. Sidecar / Ambient-Trace / Raw-Error-Output Anti-Drift Gate -----------

(defparameter *banned-observability-tokens*
  '("subsystem_log"
    "emit_subsystem_log"
    "SubsystemLogEmitter"
    "build_subsystem_log_emitter"
    "RingTraceEmitter"
    "trace_emitter"
    "emit_ring_trace_str"
    "emit_ring_debug"
    "emit_internal_debug_with_trace"
    "active_trace"
    "current_trace_ids"
    "set_active_trace_ids"
    "refresh_active_trace_ids"
    "emit_auth_failure"
    "TargetLogHook"
    "LogHook"
    "emit_target_debug"
    "trace-fibers-p"
    "scheduler-set-trace-fibers"
    "%sync-scheduler-fiber-trace"
    "%emit-fiber-debug"
    "ffi_call enter"
    "ffi_call exit")
  "Permanently banned sidecar logging, ambient trace-id, and fiber-trace tokens across
   `crates/mandrill_runtime/src/` and `cl/` (Addendum 15 Section 15.2 Gate 2).")

(defun %walk-dir-files-raw (root ext)
  "Walk ROOT for files with extension EXT without skipping `crates/`."
  (let ((acc nil))
    (labels ((rec (dir)
               (dolist (entry (directory (merge-pathnames #P"*.*" dir)))
                 (when (and (pathname-name entry)
                            (string-equal (or (pathname-type entry) "") ext))
                   (push entry acc)))
               (dolist (sub (directory (merge-pathnames #P"*/" dir)))
                 (let ((last-dir (car (last (pathname-directory sub)))))
                   (unless (member last-dir '(".git" ".jj" "target" "node_modules")
                                   :test #'string-equal)
                     (rec sub))))))
      (when (probe-file root) (rec root)))
    (sort acc #'string< :key #'namestring)))

(defun %scan-file-for-banned-tokens (file tokens &key extra-pred)
  (let ((rel (%rel-path file)))
    (with-open-file (in file :direction :input :external-format :utf-8)
      (loop for line = (read-line in nil nil)
            for line-no from 1
            while line do
              (let ((hits nil))
                (dolist (tok tokens)
                  (when (search tok line :test #'char=)
                    (push tok hits)))
                (when extra-pred
                  (let ((extra-hit (funcall extra-pred line)))
                    (when extra-hit (push extra-hit hits))))
                (when hits
                  (record-violation
                   :banned-observability-sidecar
                   (format nil "~A:~D" rel line-no)
                   (format nil "Forbidden sidecar/ambient-trace/raw-error token(s): ~{~A~^, ~}"
                           (nreverse hits)))))))))

(defun %check-observability-anti-drift (root)
  "Enforce Addendum 15 Section 15.2 Gate 2 across BOTH `cl/` and `crates/mandrill_runtime/src/`:
   1. Zero banned sidecar/ambient-trace/fiber-trace/FFI-log-spam tokens.
   2. Zero raw `(format *error-output*` runtime error bypasses in `cl/effect/`, `cl/effect_ring/`,
      and `cl/mer/` (explicitly exempting `cl/mer/cli.lisp` top-level `sb-ext:exit` handler and
      `cl/mer/compile-check.lisp` standalone compile-fail harness)."
  (let ((rust-dir (merge-pathnames #P"crates/mandrill_runtime/src/" root))
        (cl-dir   (merge-pathnames #P"cl/" root)))
    (when (probe-file rust-dir)
      (dolist (f (%walk-dir-files-raw rust-dir "rs"))
        (%scan-file-for-banned-tokens f *banned-observability-tokens*)))
    (when (probe-file cl-dir)
      (dolist (f (%walk-dir-files-raw cl-dir "lisp"))
        (let* ((rel (%rel-path f))
               (check-err-out-p
                 (and (or (%starts-with-p rel "cl/effect/")
                          (%starts-with-p rel "cl/effect_ring/")
                          (%starts-with-p rel "cl/mer/"))
                      (not (string= rel "cl/mer/cli.lisp"))
                      (not (string= rel "cl/mer/compile-check.lisp")))))
          (unless (string= rel "cl/tests/trivium-gate.lisp")
            (%scan-file-for-banned-tokens
             f *banned-observability-tokens*
             :extra-pred (when check-err-out-p
                           (lambda (line)
                             (when (search "(format *error-output*" line :test #'char-equal)
                               "(format *error-output*"))))))))))

;;; 6. Runner -----------------------------------------------------------------

(defun run-trivium-gate (&optional (argv sb-ext:*posix-argv*))
  (setf *violations* nil)
  (multiple-value-bind (show-all root cli-dirs cli-lib-dirs)
      (%parse-cli-args argv)
    (let* ((*workspace-root* root)
           (scan-roots
             (if cli-dirs
                 (mapcar (lambda (d) (%ensure-dir-pathname d root)) cli-dirs)
                 (list root)))
           (extra-lib-prefixes
             (mapcar (lambda (d) (%rel-path (%ensure-dir-pathname d root))) cli-lib-dirs))
           ;; Auto-discover EVERY `.asd` tree and EVERY `.lisp` file across all scan roots
           (all-asd-files
             (remove-duplicates
              (mapcan (lambda (d) (%walk-files d "asd")) scan-roots)
              :test #'equal :key #'namestring))
           (asd-trees
             (remove-duplicates
              (mapcar (lambda (p) (make-pathname :name nil :type nil :defaults p)) all-asd-files)
              :test #'equal :key #'namestring))
           (all-lisp-files
             (remove-duplicates
              (mapcan (lambda (d) (%walk-files d "lisp")) scan-roots)
              :test #'equal :key #'namestring))
           (lib-files    nil)
           (formal-files nil)
           (test-files   nil)
           (app-files    nil)
           (app-dirs     nil))
      ;; Classify every discovered `.lisp` file automatically (zero hardcoded project list!)
      (dolist (f all-lisp-files)
        (let ((rel (%rel-path f)))
          (cond
            ((%formal-file-p rel) (push f formal-files))
            ((%test-or-build-file-p rel f) (push f test-files))
            ((%lib-file-p rel extra-lib-prefixes) (push f lib-files))
            (t
             (push f app-files)
             (pushnew (%top-dir-of rel) app-dirs :test #'string=)))))
      (setf lib-files    (nreverse lib-files)
            formal-files (nreverse formal-files)
            test-files   (nreverse test-files)
            app-files    (nreverse app-files)
            app-dirs     (sort app-dirs #'string<))

      ;; Register all discovered ASDF trees and load core framework packages when present
      (asdf:initialize-source-registry
       `(:source-registry
         (:tree ,(merge-pathnames #P"cl/" root))
         ,@(mapcar (lambda (tree) `(:tree ,tree)) asd-trees)
         :inherit-configuration))
      (when (asdf:find-system "mer" nil)
        (asdf:load-system "mer" :verbose nil))

      (let ((public-packages (%discover-library-packages lib-files)))
        (%check-no-ct-files scan-roots)
        (when (null cli-dirs)
          (%check-package-equivocations public-packages)
          (%check-package-grammar-explosion public-packages (append test-files app-files))
          (%check-observability-anti-drift root))
        (%check-cl-libraries public-packages lib-files test-files app-files)
        (%check-consumer-apps app-files)
        (%check-formal-books formal-files lib-files app-files scan-roots))

      (let ((ordered (nreverse *violations*))
            (counts  (make-hash-table :test 'eq)))
        (dolist (v ordered)
          (incf (gethash (first v) counts 0)))
        (format t "~%=== Mandrill Extreme Trivium + Clojure Data/FP + LOL Automated Gate ===~%")
        (format t "Scope: ~D library file(s), ~D formal book(s), ~D app/project file(s) (~{~A~^, ~}), ~D test/build file(s)~%"
                (length lib-files)
                (length formal-files)
                (length app-files)
                (or app-dirs '("none"))
                (length test-files))
        (if (null ordered)
            (progn
              (format t "[PASS] 0 violations across all discovered Common Lisp + Coalton files.~%")
              (finish-output)
              t)
            (progn
              (format t "[FAIL] ~D violation(s) detected:~%~%" (length ordered))
              (format t "Summary by category:~%")
              (let ((pairs nil))
                (maphash (lambda (k v) (push (cons k v) pairs)) counts)
                (dolist (p (sort pairs #'> :key #'cdr))
                  (format t "  ~3D  ~A~%" (cdr p) (car p))))
              (let ((limit (if show-all (length ordered) (min 60 (length ordered)))))
                (format t "~%Details (showing ~D of ~D; pass `--all` for full list):~%" limit (length ordered))
                (loop for v in ordered
                      for idx from 1 to limit do
                        (format t "  [~A] ~A: ~A~%" (first v) (second v) (third v))))
              (finish-output)
              (sb-ext:exit :code 1)))))))

(run-trivium-gate)
