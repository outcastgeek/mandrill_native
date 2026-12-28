;;;; cl/tests/negative/run-all.lisp
;;;;
;;;; Automated isolated-subprocess negative compile-fail proof runner covering ALL
;;;; 24/24 compile-time and macroexpansion-time proofs across Turso SQL, budgets,
;;;; Vite assets, Coalton HM types/capabilities, Pyramid Configurator, HTML/@ui-sdk,
;;;; C-ABI layout verification, CMS budgets, effect::Schema, i18n, and traversal.
;;;;
;;;; Usage:
;;;;   sbcl --non-interactive --load cl/tests/negative/run-all.lisp
;;;;
;;;; For every proof file, spawns a clean `sbcl --non-interactive --no-userinit`
;;;; subprocess that loads Quicklisp + `cl/` ASDF tree + `"mandrill-workspace"`,
;;;; emits an explicit post-load sentinel on stdout and stderr, and compiles the
;;;; proof file via `(compile-file ...)`.
;;;;
;;;; A proof PASSES if and only if:
;;;;   1. Harness preloading (`"mandrill-workspace"`) completed without error
;;;;      (exit code /= `+exit-code-harness-load-error+` and both sentinels observed),
;;;;   2. Compilation failed with non-zero exit code (`+exit-code-compile-condition+`,
;;;;      `+exit-code-compile-failure+`, or `+exit-code-compile-warning+`), and
;;;;   3. Post-sentinel compiler diagnostics contain the exact expected substring.
;;;;
;;;; Exits with code 0 iff all 24/24 proofs pass; exits with code 1 otherwise.

(require :asdf)

(defpackage #:mandrill-negative-proofs
  (:use #:cl)
  (:export
   #:negative-proof-case
   #:make-negative-proof-case
   #:negative-proof-case-id
   #:negative-proof-case-category
   #:negative-proof-case-filename
   #:negative-proof-case-expected-substring
   #:negative-proof-result
   #:negative-proof-result-case
   #:negative-proof-result-passed-p
   #:negative-proof-result-exit-code
   #:negative-proof-result-elapsed-ms
   #:negative-proof-result-reason
   #:negative-proof-result-output
   #:*negative-proof-specs*
   #:run-single-negative-proof
   #:run-all-negative-proofs))

(in-package #:mandrill-negative-proofs)

;;; ---------------------------------------------------------------------------
;;; Named Constants & Workspace Paths
;;; ---------------------------------------------------------------------------

(defconstant +exit-code-ok+                 0)
(defconstant +exit-code-compile-condition+  1)
(defconstant +exit-code-compile-failure+    2)
(defconstant +exit-code-compile-warning+    3)
(defconstant +exit-code-missing-file+      -1)
(defconstant +exit-code-harness-load-error+ 99)
(defconstant +ms-per-second+                1000)
(defconstant +temp-fasl-nonce-bound+        1000000)
(defconstant +default-excerpt-max-chars+    700)

(defparameter *harness-sentinel* "---MANDRILL-NEG-PROOF-BEGIN---"
  "Marker emitted to stdout and stderr after `mandrill-workspace` loads and before `compile-file`.")

(defparameter *negative-proofs-dir*
  (let ((this-file (or *load-truename* *compile-file-truename*)))
    (if this-file
        (make-pathname :name nil :type nil :defaults this-file)
        (truename (merge-pathnames #P"cl/tests/negative/" *default-pathname-defaults*))))
  "Directory containing all 24 negative proof `.lisp` files and `fixture-static/`.")

(defparameter *cl-workspace-dir*
  (truename (merge-pathnames #P"../"
                             (truename (merge-pathnames #P"../" *negative-proofs-dir*))))
  "Absolute pathname of the `cl/` ASDF workspace root.")

(defparameter *quicklisp-setup-path*
  (merge-pathnames #P"quicklisp/setup.lisp" (user-homedir-pathname))
  "Default Quicklisp `setup.lisp` path for isolated subprocesses.")

;;; ---------------------------------------------------------------------------
;;; Data Structures & Full 24/24 Proof Matrix
;;; ---------------------------------------------------------------------------

(defstruct (negative-proof-case
            (:constructor make-negative-proof-case
                (&key id category filename expected-substring)))
  "Declarative specification of one negative compile-fail proof."
  (id "" :type string)
  (category "" :type string)
  (filename "" :type string)
  (expected-substring "" :type string))

(defstruct (negative-proof-result
            (:constructor make-negative-proof-result
                (&key proof-case passed-p exit-code elapsed-ms reason output)))
  "Captured execution result for one isolated negative compile-fail proof."
  (proof-case nil)
  (passed-p nil :type boolean)
  (exit-code 0 :type integer)
  (elapsed-ms 0 :type integer)
  (reason "" :type string)
  (output "" :type string))

(defun negative-proof-result-case (res)
  "Accessor for the `negative-proof-case` of RES."
  (negative-proof-result-proof-case res))

(defparameter *negative-proof-specs*
  (mapcar (lambda (row)
            (destructuring-bind (id category filename expected) row
              (make-negative-proof-case
               :id id :category category :filename filename :expected-substring expected)))
          '(("1"  "Turso SQL"          "01-sql-unknown-column.lisp"                   "SQL describe failed")
            ("2"  "Turso SQL"          "02-sql-unknown-named-param.lisp"              "Unknown named SQL parameter :typo_param")
            ("2b" "Turso SQL CRUD"     "02b-sql-crud-unknown-column.lisp"             "SQL describe failed")
            ("3"  "Turso Migrations"   "03-sql-broken-down-migration.lisp"            "migration v1 (Apply)")
            ("4"  "Turso Migrations"   "04-sql-non-monotonic-migrations.lisp"         "migration versions must be strictly increasing")
            ("5"  "Memory Budget"      "05-budget-underbudgeted.lisp"                 "is below exact Rust demand")
            ("6"  "Vite Assets"        "06-vite-missing-key.lisp"                     "VITE_ERR_MISSING_KEY")
            ("7"  "Nominal IDs"        "07-coalton-nominal-id-mismatch.lisp"          "Type mismatch")
            ("8"  "Exhaustive ADTs"    "08-coalton-non-exhaustive-match.lisp"         "non-exhaustive match")
            ("9"  "Capabilities (R)"   "09-coalton-missing-capability.lisp"           "Unknown instance")
            ("10" "Pyramid Config"     "10-mer-duplicate-route-conflict.lisp"         "Route conflict")
            ("11" "Pyramid Config"     "11-mer-cyclic-tweens.lisp"                    "Cycle detected in tween graph")
            ("12" "Pyramid Config"     "12-mer-cyclic-view-derivers.lisp"             "Cycle detected in view derivers")
            ("13" "Pyramid Config"     "13-mer-unknown-route-or-renderer.lisp"        "Unknown route")
            ("14" "Pyramid Security"   "14-mer-permission-without-security-policy.lisp" "Missing ISecurityPolicy")
            ("15" "Pyramid Security"   "15-mer-protected-view-missing-csrf-grant.lisp"  "Type mismatch")
            ("16" "Reverse URLs"       "16-mer-reverse-url-param-mismatch.lisp"       "Unknown capture parameter")
            ("17" "HTML & @ui-sdk/web" "17-html-invalid-tag-or-ui-sdk-role.lisp"      "Forbidden hand-rolled ARIA widget role")
            ("18" "ABI Drift"          "18-ffi-abi-drift.lisp"                        "Mandrill C-ABI layout mismatch")
            ("19" "CMS Extension"      "19-cms-missing-budget-or-capability.lisp"     "Missing :cms budget")
            ("20" "effect::Schema"     "20-effect-schema-missing-instance.lisp"       "Unknown instance")
            ("21" "Localized i18n"     "21-i18n-unknown-key-or-arg-mismatch.lisp"     "Unknown message key")
            ("22" "Layer-1 Pipeline"   "22-pipeline-invalid-stage-conflict.lisp"      "Invalid pipeline stage")
            ("23" "Traversal"          "23-traversal-non-traversable-root.lisp"       "Unknown instance")
            ("24" "Server Config"      "invalid-server-config.lisp"                   ":server config rejected by ACL2 Domain 18 validator")
            ("25" "Web CORS Policy"    "invalid-web-cors-credentials.lisp"            ":web CORS policy rejected by ACL2 Domain 19 validator")
            ("26" "Security V2 Policy" "invalid-security-v2-password.lisp"            ":security V2 identity policy rejected by ACL2 Domain 21 validator")
            ("27" "OTel Span Context"  "invalid-otel-with-span.lisp"                  "rejected by ACL2 route-tracing-metadata")))
  "Authoritative 28/28 compile-time and macroexpansion-time negative compile-fail proofs.")

;;; ---------------------------------------------------------------------------
;;; Isolated SBCL Subprocess Execution Helpers
;;; ---------------------------------------------------------------------------

(defun %resolve-sbcl-executable ()
  "Return the exact SBCL executable path for spawning isolated negative-proof subprocesses."
  (or #+sbcl (when (and (boundp 'sb-ext:*runtime-pathname*)
                        sb-ext:*runtime-pathname*
                        (probe-file sb-ext:*runtime-pathname*))
               (namestring sb-ext:*runtime-pathname*))
      "sbcl"))

(defun %extract-post-sentinel (text sentinel)
  "Return substring of TEXT strictly following SENTINEL (or empty string if absent)."
  (let ((pos (search sentinel text)))
    (if pos
        (subseq text (+ pos (length sentinel)))
        "")))

(defun %sanitize-id-for-filename (id)
  "Keep only ASCII alphanumerics and dashes from proof ID for temp FASL naming."
  (map 'string
       (lambda (ch)
         (if (or (alphanumericp ch) (char= ch #\-)) ch #\_))
       id))

(defun %build-subprocess-driver (ql-setup-str cl-dir-str proof-str tmp-fasl-str)
  "Build the SBCL `--eval` form that loads `mandrill-workspace` and compiles PROOF-STR."
  (format nil
          "(progn ~
             (handler-case ~
                 (progn ~
                   (when (probe-file ~S) ~
                     (load ~S :verbose nil :print nil)) ~
                   (asdf:initialize-source-registry ~
                     (list :source-registry ~
                           (list :tree (pathname ~S)) ~
                           :inherit-configuration)) ~
                   (asdf:load-system ~S :verbose nil) ~
                   (format *standard-output* \"~~%~~A~~%\" ~S) ~
                   (finish-output *standard-output*) ~
                   (format *error-output* \"~~%~~A~~%\" ~S) ~
                   (finish-output *error-output*)) ~
               (error (c) ~
                 (format *error-output* \"~~%HARNESS-LOAD-ERROR: ~~A~~%\" c) ~
                 (finish-output *error-output*) ~
                 (sb-ext:exit :code ~D))) ~
             (handler-case ~
                 (let ((non-style-warnings nil)) ~
                   (multiple-value-bind (fasl warnings-p failure-p) ~
                       (handler-bind ~
                           ((warning ~
                              (lambda (w) ~
                                (unless (typep w 'style-warning) ~
                                  (push (princ-to-string w) non-style-warnings) ~
                                  (format *error-output* \"~~%COMPILE-FAIL-WARNING: ~~A~~%\" w) ~
                                  (finish-output *error-output*))))) ~
                         (compile-file (pathname ~S) ~
                                       :output-file (pathname ~S) ~
                                       :verbose nil ~
                                       :print nil)) ~
                     (declare (ignore fasl warnings-p)) ~
                     (cond ~
                       (failure-p (sb-ext:exit :code ~D)) ~
                       (non-style-warnings (sb-ext:exit :code ~D)) ~
                       (t (sb-ext:exit :code ~D))))) ~
               (error (c) ~
                 (format *error-output* \"~~%COMPILE-FAIL-CONDITION: ~~A~~%\" c) ~
                 (finish-output *error-output*) ~
                 (sb-ext:exit :code ~D))))"
          ql-setup-str
          ql-setup-str
          cl-dir-str
          "mandrill-workspace"
          *harness-sentinel*
          *harness-sentinel*
          +exit-code-harness-load-error+
          proof-str
          tmp-fasl-str
          +exit-code-compile-failure+
          +exit-code-compile-warning+
          +exit-code-ok+
          +exit-code-compile-condition+))

(defun run-single-negative-proof (proof-case &key (proofs-dir *negative-proofs-dir*)
                                                  (cl-dir *cl-workspace-dir*)
                                                  (ql-setup *quicklisp-setup-path*))
  "Run PROOF-CASE in an isolated `sbcl --non-interactive --no-userinit` subprocess
and return a `negative-proof-result`."
  (let* ((id (negative-proof-case-id proof-case))
         (filename (negative-proof-case-filename proof-case))
         (expected (negative-proof-case-expected-substring proof-case))
         (proof-path (merge-pathnames (pathname filename) proofs-dir))
         (start-time (get-internal-real-time)))
    (unless (probe-file proof-path)
      (return-from run-single-negative-proof
        (make-negative-proof-result
         :proof-case proof-case
         :passed-p nil
         :exit-code +exit-code-missing-file+
         :elapsed-ms 0
         :reason (format nil "Missing proof file: ~A" (namestring proof-path))
         :output "")))
    (let* ((proof-str (namestring (truename proof-path)))
           (cl-dir-str (namestring (truename cl-dir)))
           (ql-setup-str (namestring ql-setup))
           (stamp (get-universal-time))
           (nonce (random +temp-fasl-nonce-bound+))
           (safe-id (%sanitize-id-for-filename id))
           (tmp-fasl-str (format nil "/tmp/mandrill-neg-~A-~D-~D.fasl" safe-id stamp nonce))
           (driver (%build-subprocess-driver ql-setup-str cl-dir-str proof-str tmp-fasl-str))
           (sbcl-bin (%resolve-sbcl-executable)))
      (unwind-protect
           (multiple-value-bind (stdout stderr exit-code)
               (uiop:run-program
                (list sbcl-bin
                      "--non-interactive"
                      "--no-userinit"
                      "--eval" "(require :asdf)"
                      "--eval" driver)
                :output :string
                :error-output :string
                :ignore-error-status t)
             (let* ((elapsed-ms
                      (round (* +ms-per-second+ (- (get-internal-real-time) start-time))
                             internal-time-units-per-second))
                    (out-str (or stdout ""))
                    (err-str (or stderr ""))
                    (full-combined (concatenate 'string out-str err-str))
                    (sentinel-ok-p (not (null (and (search *harness-sentinel* out-str)
                                                   (search *harness-sentinel* err-str)))))
                    (harness-ok-p (not (null (and (/= exit-code +exit-code-harness-load-error+)
                                                  (null (search "HARNESS-LOAD-ERROR:" full-combined))
                                                  sentinel-ok-p))))
                    (compile-output (if sentinel-ok-p
                                        (concatenate
                                         'string
                                         (%extract-post-sentinel out-str *harness-sentinel*)
                                         (%extract-post-sentinel err-str *harness-sentinel*))
                                        full-combined))
                    (nonzero-p (/= exit-code +exit-code-ok+))
                    (diag-match-p (not (null (and (plusp (length expected))
                                                  (search expected compile-output)))))
                    (passed-p (and harness-ok-p nonzero-p diag-match-p))
                    (reason
                      (cond
                        ((not harness-ok-p)
                         (format nil "Harness load failure before compile-file (exit=~D)" exit-code))
                        ((not nonzero-p)
                         "FALSE NEGATIVE: proof file compiled cleanly with exit 0")
                        ((not diag-match-p)
                         (format nil "Diagnostic mismatch: missing ~S (exit=~D)" expected exit-code))
                        (t "OK"))))
               (make-negative-proof-result
                :proof-case proof-case
                :passed-p passed-p
                :exit-code exit-code
                :elapsed-ms elapsed-ms
                :reason reason
                :output compile-output)))
        (when (probe-file tmp-fasl-str)
          (ignore-errors (delete-file tmp-fasl-str)))))))

;;; ---------------------------------------------------------------------------
;;; Summary Reporting & Runner Entrypoint
;;; ---------------------------------------------------------------------------

(defun %trim-diagnostic-excerpt (text &key (max-chars +default-excerpt-max-chars+))
  "Extract a compact diagnostic excerpt for failure reporting."
  (let ((trimmed (string-trim '(#\Space #\Tab #\Newline #\Return) (or text ""))))
    (if (<= (length trimmed) max-chars)
        trimmed
        (concatenate 'string (subseq trimmed 0 max-chars) "...[truncated]"))))

(defun %print-summary-table (results total-ms)
  "Print a complete summary table covering all 24 negative proofs."
  (let ((passed-count (count-if #'negative-proof-result-passed-p results))
        (total-count (length results)))
    (format t "~%~%================================================================================================================~%")
    (format t "MANDRILL NEGATIVE COMPILE-FAIL PROOF MATRIX SUMMARY (~D/~D PASSED in ~D ms)~%"
            passed-count total-count total-ms)
    (format t "================================================================================================================~%")
    (format t "~4A | ~6A | ~4A | ~7A | ~48A | ~A~%"
            "ID" "STATUS" "EXIT" "TIME" "PROOF FILE" "EXPECTED SUBSTRING")
    (format t "-----+--------+------+---------+--------------------------------------------------+-------------------------------~%")
    (dolist (res results)
      (let ((spec (negative-proof-result-case res)))
        (format t "~4A | ~6A | ~4D | ~5Dms | ~48A | ~A~%"
                (negative-proof-case-id spec)
                (if (negative-proof-result-passed-p res) "PASS" "FAIL")
                (negative-proof-result-exit-code res)
                (negative-proof-result-elapsed-ms res)
                (negative-proof-case-filename spec)
                (negative-proof-case-expected-substring spec))))
    (format t "================================================================================================================~%")
    (dolist (res results)
      (unless (negative-proof-result-passed-p res)
        (let ((spec (negative-proof-result-case res)))
          (format *error-output* "~%[FAIL] Proof #~A (~A): ~A~%"
                  (negative-proof-case-id spec)
                  (negative-proof-case-filename spec)
                  (negative-proof-result-reason res))
          (format *error-output* "  Captured output:~%  ~A~%"
                  (%trim-diagnostic-excerpt (negative-proof-result-output res))))))
    (finish-output *standard-output*)
    (finish-output *error-output*)
    (= passed-count total-count)))

(defun %verify-fixtures-present (proofs-dir)
  "Verify that `fixture-static/manifest.json` and all 24 proof files exist on disk."
  (let ((manifest (merge-pathnames #P"fixture-static/manifest.json" proofs-dir)))
    (unless (probe-file manifest)
      (error "Missing Vite negative-proof fixture: ~A" (namestring manifest))))
  (dolist (spec *negative-proof-specs*)
    (let ((path (merge-pathnames (pathname (negative-proof-case-filename spec)) proofs-dir)))
      (unless (probe-file path)
        (error "Missing negative proof file for #~A: ~A"
               (negative-proof-case-id spec) (namestring path)))))
  t)

(defun run-all-negative-proofs (&key (exit-on-complete nil)
                                     (proofs-dir *negative-proofs-dir*)
                                     (cl-dir *cl-workspace-dir*)
                                     (ql-setup *quicklisp-setup-path*))
  "Run ALL 24/24 compile-time and macroexpansion-time negative compile-fail proofs,
print a full summary table, and return T iff all 24/24 pass.
When EXIT-ON-COMPLETE is non-NIL, terminates SBCL with code 0 on 24/24 pass or 1 otherwise."
  (format t "~%=== Running Mandrill 24/24 Compile-Time Negative Proof Matrix ===~%")
  (format t "  Proofs directory : ~A~%" (namestring proofs-dir))
  (format t "  CL workspace     : ~A~%" (namestring cl-dir))
  (finish-output *standard-output*)
  (%verify-fixtures-present proofs-dir)
  (let ((suite-start (get-internal-real-time))
        (results nil))
    (dolist (spec *negative-proof-specs*)
      (let ((res (run-single-negative-proof spec
                                            :proofs-dir proofs-dir
                                            :cl-dir cl-dir
                                            :ql-setup ql-setup)))
        (format t "  [~4A] #~2A (~A) -> exit=~D (~Dms) ~A~%"
                (if (negative-proof-result-passed-p res) "PASS" "FAIL")
                (negative-proof-case-id spec)
                (negative-proof-case-filename spec)
                (negative-proof-result-exit-code res)
                (negative-proof-result-elapsed-ms res)
                (negative-proof-result-reason res))
        (finish-output *standard-output*)
        (push res results)))
    (let* ((ordered (nreverse results))
           (total-ms (round (* +ms-per-second+ (- (get-internal-real-time) suite-start))
                            internal-time-units-per-second))
           (all-passed (%print-summary-table ordered total-ms)))
      (when exit-on-complete
        (let ((code (if all-passed +exit-code-ok+ +exit-code-compile-condition+)))
          #+sbcl (sb-ext:exit :code code)
          #-sbcl (uiop:quit code)))
      all-passed)))

;;; Auto-execute when invoked via `sbcl --non-interactive --load cl/tests/negative/run-all.lisp`
(unless (uiop:getenv "MANDRILL_NEG_NO_AUTORUN")
  (run-all-negative-proofs :exit-on-complete t))
