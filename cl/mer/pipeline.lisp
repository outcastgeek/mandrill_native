;;;; cl/mer/pipeline.lisp
;;;;
;;;; Declarative Layer-1 Rust `crates/effect_server::Pipeline` stage validation &
;;;; installation standing directly on `effect-server:PipelineStageSpec` (zero duplicate
;;;; record types or cross-package equivocations) and Rust `comptime-validate-pipeline-stage`
;;;; (Negative Proof #22).

(cl:in-package #:mer)

(coalton-toplevel

  ;; Canonical Stage Constructors (returning `srv:PipelineStageSpec` directly) -

  (declare pipeline-before-security-headers (U32 -> srv:PipelineStageSpec))
  (define (pipeline-before-security-headers order)
    (srv:pipeline-stage :phase :before :order order :name "security_headers" :key "" :value ""))

  (declare pipeline-before-pinned-localization (U32 * String -> srv:PipelineStageSpec))
  (define (pipeline-before-pinned-localization order catalog-name)
    (srv:pipeline-stage :phase :before :order order :name "pinned_localization" :key "catalog" :value catalog-name))

  (declare pipeline-preconditions-etag (U32 * String * String -> srv:PipelineStageSpec))
  (define (pipeline-preconditions-etag order path-filter etag-value)
    (srv:pipeline-stage :phase :preconditions :order order :name "etag_preconditions" :key path-filter :value etag-value))

  (declare pipeline-after-compression (U32 * String -> srv:PipelineStageSpec))
  (define (pipeline-after-compression order encoding)
    (srv:pipeline-stage :phase :after :order order :name "compression" :key "encoding" :value encoding))

  (declare pipeline-after-output-cache (U32 * String -> srv:PipelineStageSpec))
  (define (pipeline-after-output-cache order policy-name)
    (srv:pipeline-stage :phase :after :order order :name "output_cache" :key "policy" :value policy-name))

  (declare pipeline-after-set-header (U32 * String * String -> srv:PipelineStageSpec))
  (define (pipeline-after-set-header order header-name header-value)
    (srv:pipeline-stage :phase :after :order order :name "set_header" :key header-name :value header-value))

  (declare pipeline-on-exit-metrics (U32 * String -> srv:PipelineStageSpec))
  (define (pipeline-on-exit-metrics order metric-namespace)
    (srv:pipeline-stage :phase :on-exit :order order :name "metrics" :key "namespace" :value metric-namespace))

  ;; Phase-Placement & Parameter Validation (Rust `comptime-validate-pipeline-stage`)

  (define (%phase-label phase)
    (match phase
      ((srv:PhaseBefore)        "Before")
      ((srv:PhasePreconditions) "Preconditions")
      ((srv:PhaseAfter)         "After")
      ((srv:PhaseOnExit)        "OnExit")))

  (declare validate-pipeline-stage (srv:PipelineStageSpec -> (Result String srv:PipelineStageSpec)))
  (define (validate-pipeline-stage cfg)
    "Strictly validate phase placement and parameters of `cfg` via Rust `comptime-validate-pipeline-stage`."
    (let ((phase-code (srv:pipeline-phase-code (srv:pipeline-stage-phase cfg)))
          (name       (srv:pipeline-stage-name cfg))
          (key        (srv:pipeline-stage-key cfg))
          (val        (srv:pipeline-stage-value cfg)))
      (let ((check (lisp (-> eff:RawVal) (phase-code name key val)
                     (cl:multiple-value-bind (ok-p _st diag)
                         (effect-server-internal:comptime-validate-pipeline-stage phase-code name key val)
                       (cl:declare (cl:ignore _st))
                       (cl:if ok-p
                              (cl:cons cl:t "")
                              (cl:cons cl:nil (cl:or diag "Invalid pipeline stage")))))))
        (if (lisp (-> Boolean) (check) (cl:car check))
            (Ok cfg)
            (Err (lisp (-> String) (check) (cl:cdr check)))))))

  ;; Runtime Stage Registration ------------------------------------------------

  (define (%normalized-stage-key name key)
    (if (== name "set_header") (str:downcase key) key))

  (define (%stage-conflict-in-seen? phase name norm-key seen)
    (match seen
      ((Nil) False)
      ((Cons (Tuple p (Tuple n k)) rest)
       (or (and (== p phase) (== n name) (== k norm-key))
           (%stage-conflict-in-seen? phase name norm-key rest)))))

  (declare %validate-all-stages ((List srv:PipelineStageSpec) * (List (Tuple srv:PipelinePhase (Tuple String String))) -> (Result srv:ServerError Unit)))
  (define (%validate-all-stages stages seen)
    (match stages
      ((Nil) (Ok Unit))
      ((Cons cfg rest)
       (do
         (valid <- (match (validate-pipeline-stage cfg)
                     ((Err msg) (Err (srv:ServerInvalidConfig msg)))
                     ((Ok v)    (Ok v))))
         (let phase = (srv:pipeline-stage-phase valid))
         (let name = (srv:pipeline-stage-name valid))
         (let norm-key = (%normalized-stage-key name (srv:pipeline-stage-key valid)))
         (if (%stage-conflict-in-seen? phase name norm-key seen)
             (Err (srv:ServerConflict
                   (eff:cat "Conflicting duplicate pipeline stage '" name
                            "' for key '" norm-key "' in phase " (%phase-label phase))))
             (%validate-all-stages rest (Cons (Tuple phase (Tuple name norm-key)) seen)))))))

  (define (%install-stages-loop remaining)
    (match remaining
      ((Nil) (eff:eff-unit))
      ((Cons cfg rest)
       (do
         (_ <- (srv:server-register-pipeline-stage cfg))
         (%install-stages-loop rest)))))

  (declare install-pipeline-stages (eff:HasRuntime :r => (List srv:PipelineStageSpec) -> (eff:Effect :r srv:ServerError Unit)))
  (define (install-pipeline-stages stages)
    "Validate every stage in `stages` and register all stages onto Rust Layer-1 `Pipeline`."
    (do
      (_ <- (eff:eff-from-result (%validate-all-stages stages Nil)))
      (%install-stages-loop stages))))
