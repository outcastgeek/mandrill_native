;;;; domain-types.lisp
(cl:in-package #:roastlog)

;; 1. Nominal ID wrapper (def-id): prevents passing a RoasterId where BatchId is expected
(eff:def-id BatchId   :string)
(eff:def-id RoasterId :string)

;; 2. Write-safe ADT enum (def-enum): automatically generates Eq, string parse/format,
;;    SQL cell codec (FromSqlCell / ToSqlParam), JSON codec, and HTML writer unless disabled.
(eff:def-enum RoastLevel ()
  (RoastLight  "light")
  (RoastMedium "medium")
  (RoastDark   "dark"))

;; 3. Typed record (def-record): derives Eq + Rust JsonWriter encoder (:derive (:eq :json)).
;;    Field names convert automatically from kebab-case to snake_case on the JSON wire
;;    (:weight-grams -> "weight_grams"), or override explicitly with :json "custom_key".
(def-record BatchJson (:derive (:eq :json))
  (:id            :i64)
  (:slug          :string)
  (:origin        :string)
  (:roast-level   :string)
  (:weight-grams  :i64)
  (:cupping-score (:opt :i64))
  (:notes         :string))

(def-record BatchListJson (:derive (:eq :json))
  (:items (:list BatchJson))
  (:total :i64))

;; 4. Exhaustive domain error ADT (eff:def-domain-error) + IntoMerError mapping
(eff:def-domain-error RoastError
  (BatchNotFound      :string)
  (DuplicateBatchSlug :string)
  (InvalidTransition  :string :string)
  (RoasterOffline     :string))

(coalton-toplevel
  (define-instance (IntoMerError RoastError)
    (define (into-mer-error err)
      (match err
        ((BatchNotFound slug)         (mer:HttpNotFound (cat "batch_not_found:" slug)))
        ((DuplicateBatchSlug slug)    (mer:HttpConflict (cat "duplicate_slug:" slug)))
        ((InvalidTransition from to)  (mer:HttpConflict (cat "cannot_transition:" from "->" to)))
        ((RoasterOffline name)        (mer:HttpServiceUnavailable (cat "roaster_offline:" name)))
        ))))

;; Form 1: Self-defining request input schema (generates CreateBatchInput + CreateBatchInput-schema)
(def-schema CreateBatchInput
  (:map
   (:slug           (:slug   :error "invalid_slug"))
   (:origin         (:string :trim t :min 2 :max 80 :error "invalid_origin"))
   (:roast-level    (:enum   "light" "medium" "dark" :error "invalid_roast_level"))
   (:weight-grams   (:i64    :min 100 :max 50000 :default 1000 :error "invalid_weight"))
   (:cupping-score  (:opt    (:i64 :min 50 :max 100 :error "invalid_cupping_score")))
   (:notes          (:string :trim t :max 500 :default ""))
   (:roaster-id     (:opt    (:uuid :error "invalid_roaster_id")))
   ))

;; Query parameter schema (decoded identically via decode-query!)
(def-schema BatchQueryInput
  (:map
   (:roast-level (:string :trim t :default ""))
   (:min-score   (:i64    :min 0 :max 100 :default 0 :error "invalid_min_score"))
   (:limit       (:i64    :min 1 :max 100 :default 25 :error "invalid_limit"))
   ))

;; Form 2: Refined & transformed reusable scalar schema
(eff:def-schema lot-code-schema :string
  (:refine (fn (s) (eff:str-starts-with? s "LOT-"))
           "lot_code_must_start_with_LOT"
           (:string :trim t :min 6 :max 24)))


