;;;; cl/effect_cms/platform.lisp
;;;;
;;;; Phase R15b full `crates/effect_cms` platform wrappers (all 16 new C-ABI
;;;; exports) and ACL2 Domain 22 (`mandrill-formal-kernels:cms-*`) pure
;;;; guard-verified kernel wiring.

(in-package #:effect-cms)

;; Enums matching `cms_abi.rs` ------------------------------------------------

(coalton-toplevel

  (define-type CmsRouteMode
    CmsRouteSplit
    CmsRouteUnified
    CmsRouteDefault)

  (declare cms-route-mode->u32 (CmsRouteMode -> U32))
  (define (cms-route-mode->u32 m)
    (match m
      ((CmsRouteSplit)   (lisp (-> U32) () ffi:+mandrill-cms-route-mode-split+))
      ((CmsRouteUnified) (lisp (-> U32) () ffi:+mandrill-cms-route-mode-unified+))
      ((CmsRouteDefault) (lisp (-> U32) () ffi:+mandrill-cms-route-mode-default+))))

  (define-type CmsAccessAction
    CmsActionView
    CmsActionCreate
    CmsActionEdit
    CmsActionDelete)

  (declare cms-access-action->u32 (CmsAccessAction -> U32))
  (define (cms-access-action->u32 a)
    (match a
      ((CmsActionView)   (lisp (-> U32) () ffi:+mandrill-cms-access-view+))
      ((CmsActionCreate) (lisp (-> U32) () ffi:+mandrill-cms-access-create+))
      ((CmsActionEdit)   (lisp (-> U32) () ffi:+mandrill-cms-access-edit+))
      ((CmsActionDelete) (lisp (-> U32) () ffi:+mandrill-cms-access-delete+))))

  (define-type CmsAccessDecisionKind
    CmsDecisionAllowed
    CmsDecisionBypassed
    CmsDecisionUnauthorized
    CmsDecisionForbiddenRbac
    CmsDecisionForbiddenCsrf
    CmsDecisionStaleRevision)

  (declare cms-access-decision-kind-from-u32 (U32 -> CmsAccessDecisionKind))
  (define (cms-access-decision-kind-from-u32 code)
    (cond
      ((== code (lisp (-> U32) () ffi:+mandrill-cms-decision-allowed+))        CmsDecisionAllowed)
      ((== code (lisp (-> U32) () ffi:+mandrill-cms-decision-bypassed+))       CmsDecisionBypassed)
      ((== code (lisp (-> U32) () ffi:+mandrill-cms-decision-unauthorized+))   CmsDecisionUnauthorized)
      ((== code (lisp (-> U32) () ffi:+mandrill-cms-decision-forbidden-rbac+)) CmsDecisionForbiddenRbac)
      ((== code (lisp (-> U32) () ffi:+mandrill-cms-decision-forbidden-csrf+)) CmsDecisionForbiddenCsrf)
      (True                                                                     CmsDecisionStaleRevision))))

;; Coalton Mirror Records (`cms_abi.rs`) --------------------------------------

(eff:def-record CmsMemoryStats (:prefix cms-memory-stats)
  (:reserved-bytes            :u64)
  (:committed-bytes           :u64)
  (:active-payload-bytes      :u64)
  (:active-backing-bytes      :u64)
  (:active-allocations        :u64)
  (:rejected-allocations      :u64)
  (:cms-prepared-demand-bytes :u64)
  (:shortcode-demand-bytes    :u64)
  (:registered-resources      :u32)
  (:pending-capability-calls  :u32)
  (:prepared                  :u32))

(eff:def-record CmsPlatformConfig (:prefix cms-platform-config :builder cms-platform-config)
  (:csrf-field-name          :string       :default "_csrf")
  (:default-base-path        :string       :default "/admin/cms")
  (:default-dashboard-title  :string       :default "Dashboard")
  (:unauthorized-message-key :string       :default "")
  (:forbidden-message-key    :string       :default "")
  (:freshness-week-secs      :i64          :default (effect:seconds 7 d))
  (:freshness-month-secs     :i64          :default (effect:seconds 30 d))
  (:route-mode               CmsRouteMode  :default effect-cms:CmsRouteSplit)
  (:default-page-size        :u32          :default 20)
  (:max-filter-values        :u32          :default 0)
  (:max-query-segments       :u32          :default 0))

(eff:def-record CmsAccessCheckRequest (:prefix cms-access-check-request :builder cms-access-check-request)
  (:kind                :string)
  (:user-id             :string          :default "")
  (:granted-permissions :string          :default "")
  (:submitted-csrf      :string          :default "")
  (:expected-csrf       :string          :default "")
  (:expected-revision   :u64             :default 0)
  (:observed-revision   :u64             :default 0)
  (:action              CmsAccessAction  :default effect-cms:CmsActionView)
  (:is-authenticated    :bool :accessor cms-access-check-request-is-authenticated? :default coalton:False)
  (:is-managed          :bool :accessor cms-access-check-request-is-managed?       :default coalton:True)
  (:require-csrf        :bool :accessor cms-access-check-request-require-csrf?     :default coalton:False)
  (:flags               :u32             :default 0))

(eff:def-record CmsAccessDecision (:prefix cms-access-decision)
  (:kind          CmsAccessDecisionKind)
  (:http-status   :u32)
  (:allowed       :bool :accessor cms-access-decision-allowed?)
  (:requires-csrf :bool :accessor cms-access-decision-requires-csrf?))

(eff:def-record CmsDashboardFilterRequest (:prefix cms-dashboard-filter-request :builder cms-dashboard-filter-request)
  (:user-id             :string :default "")
  (:granted-permissions :string :default "")
  (:locale              :string :default "")
  (:base-path           :string :default "")
  (:now-unix-secs       :i64    :default 0)
  (:is-authenticated    :bool :accessor cms-dashboard-filter-request-is-authenticated? :default coalton:False))

(eff:def-record CmsRouteResolveRequest (:prefix cms-route-resolve-request :builder cms-route-resolve-request)
  (:kind        :string)
  (:surface     :string       :default "")
  (:record-id   :string       :default "")
  (:base-path   :string       :default "")
  (:locale      :string       :default "")
  (:route-mode  CmsRouteMode  :default effect-cms:CmsRouteDefault)
  (:manage-view :bool :accessor cms-route-resolve-request-manage-view? :default coalton:True))

(eff:def-record CmsMediaUploadSpec (:prefix cms-media-upload-spec :builder cms-media-upload-spec)
  (:filename     :string)
  (:content-type :string :default "")
  (:url          :string :default "")
  (:kind         :string :default "")
  (:source-kind  :string :default "")
  (:provider     :string :default "")
  (:size-bytes   :u64    :default 0)
  (:max-bytes    :u64    :default 0))

(eff:def-record CmsMediaPickerQuery (:prefix cms-media-picker-query :builder cms-media-picker-query-spec)
  (:search :string :default "")
  (:kind   :string :default "")
  (:status :string :default "")
  (:sort   :string :default "")
  (:limit  :i64    :default 20)
  (:offset :i64    :default 0))

;; ACL2 Domain 22 `cms-domain-kernel` Production Wiring (all 16 validators) ---

(coalton-toplevel

  (declare %cms-str-bytes (String -> eff:RawVal))
  (define (%cms-str-bytes s)
    (lisp (-> eff:RawVal) (s)
      (cl:loop :for ch :across s :collect (cl:char-code ch))))

  (declare cms-id-segment-safe? (String -> Boolean))
  (define (cms-id-segment-safe? segment)
    "True iff RFC 3986 `{id}` segment passes ACL2 `fk:cms-dom-id-segment-safe-p`."
    (lisp (-> Boolean) (segment)
      (cl:not (cl:null (fk:cms-dom-id-segment-safe-p
                        (cl:loop :for ch :across segment :collect (cl:char-code ch)))))))

  (declare cms-access-allowed? (Boolean * Boolean * Boolean * Boolean * Boolean -> Boolean))
  (define (cms-access-allowed? is-authed? has-res-perm? toctou-ok? is-mutating? csrf-ok?)
    "Fail-closed CMS access check via ACL2 `fk:cms-dom-access-allowed-p`."
    (lisp (-> Boolean) (is-authed? has-res-perm? toctou-ok? is-mutating? csrf-ok?)
      (cl:not (cl:null (fk:cms-dom-access-allowed-p
                        (cl:and is-authed? cl:t)
                        (cl:and has-res-perm? cl:t)
                        (cl:and toctou-ok? cl:t)
                        (cl:and is-mutating? cl:t)
                        (cl:and csrf-ok? cl:t))))))

  (declare cms-may-execute-command? (U64 * Boolean -> Boolean))
  (define (cms-may-execute-command? issue-count cancelled?)
    "W7 validation-before-mutation gate via ACL2 `fk:cms-val-may-execute-command-p`."
    (lisp (-> Boolean) (issue-count cancelled?)
      (cl:not (cl:null (fk:cms-val-may-execute-command-p issue-count cancelled?)))))

  (declare cms-relation-cardinality-ok? (U64 * U64 * U64 -> Boolean))
  (define (cms-relation-cardinality-ok? count min-bound max-bound)
    "Relation cardinality check via ACL2 `fk:cms-val-relation-cardinality-ok-p`."
    (lisp (-> Boolean) (count min-bound max-bound)
      (cl:not (cl:null (fk:cms-val-relation-cardinality-ok-p count min-bound max-bound)))))

  (declare cms-duration-breakdown-weeks (U64 -> U64))
  (define (cms-duration-breakdown-weeks total-minutes)
    (lisp (-> U64) (total-minutes) (fk:cms-tmp-breakdown-weeks total-minutes)))

  (declare cms-duration-breakdown-days (U64 -> U64))
  (define (cms-duration-breakdown-days total-minutes)
    (lisp (-> U64) (total-minutes) (fk:cms-tmp-breakdown-days total-minutes)))

  (declare cms-duration-breakdown-hours (U64 -> U64))
  (define (cms-duration-breakdown-hours total-minutes)
    (lisp (-> U64) (total-minutes) (fk:cms-tmp-breakdown-hours total-minutes)))

  (declare cms-duration-breakdown-minutes (U64 -> U64))
  (define (cms-duration-breakdown-minutes total-minutes)
    (lisp (-> U64) (total-minutes) (fk:cms-tmp-breakdown-minutes total-minutes)))

  (declare cms-duration-reconstruct-minutes (U64 * U64 * U64 * U64 -> U64))
  (define (cms-duration-reconstruct-minutes w d h m)
    (lisp (-> U64) (w d h m) (fk:cms-tmp-reconstruct-minutes w d h m)))

  (declare cms-interval-status-code (I64 * I64 * U64 * Boolean -> U32))
  (define (cms-interval-status-code now-min start-min duration-min has-start?)
    "Temporal interval status tag (`0`=Upcoming, `1`=Active, `2`=Ended, `3`=Unscheduled)."
    (lisp (-> U32) (now-min start-min duration-min has-start?)
      (fk:cms-tmp-interval-status now-min start-min duration-min has-start?)))

  (declare cms-count-hero-roles ((List U32) -> U64))
  (define (cms-count-hero-roles roles)
    (lisp (-> U64) (roles) (fk:cms-att-count-heroes roles)))

  (declare cms-promote-hero-roles ((List U32) * U64 -> (List U32)))
  (define (cms-promote-hero-roles roles target-idx)
    (lisp (-> (List U32)) (roles target-idx) (fk:cms-att-promote-hero roles target-idx)))

  (declare cms-remove-at ((List :a) * U64 -> (List :a)))
  (define (cms-remove-at items idx)
    (lisp (-> (List :a)) (items idx) (fk:cms-att-remove-at items idx)))

  (declare cms-seo-noindex? (Boolean * Boolean * Boolean -> Boolean))
  (define (cms-seo-noindex? is-draft? is-private? explicitly-noindex?)
    (lisp (-> Boolean) (is-draft? is-private? explicitly-noindex?)
      (cl:not (cl:null (fk:cms-seo-noindex-p is-draft? is-private? explicitly-noindex?)))))

  (declare cms-seo-lastmod-valid? (I64 * I64 * I64 -> Boolean))
  (define (cms-seo-lastmod-valid? year month day)
    (lisp (-> Boolean) (year month day)
      (cl:not (cl:null (fk:cms-seo-lastmod-valid-p year month day)))))

  (declare cms-slug-len-valid? (U64 * U64 -> Boolean))
  (define (cms-slug-len-valid? slug-len max-len)
    (lisp (-> Boolean) (slug-len max-len)
      (cl:not (cl:null (fk:cms-dom-slug-len-valid-p slug-len max-len)))))

  ;; Default platform config helper -------------------------------------------

  (declare default-cms-platform-config (Void -> CmsPlatformConfig))
  (define (default-cms-platform-config)
    (cms-platform-config))

  ;; 16 Phase R15b C-ABI Effect Wrappers --------------------------------------

  (declare cms-memory-stats ((eff:HasCms :r) => Void -> (eff:Effect :r CmsError CmsMemoryStats)))
  (define (cms-memory-stats)
    (let ((mk (the (U64 * U64 * U64 * U64 * U64 * U64 * U64 * U64 * U32 * U32 * U32 -> CmsMemoryStats)
                   CmsMemoryStats)))
      (%cms-ffi "cms-memory-stats"
        (fn (rt-raw) (lisp (-> (Result I32 CmsMemoryStats)) (rt-raw mk)
                       (cl:multiple-value-bind (st s) (ffi:cms-memory-stats rt-raw)
                         (cl:if (cl:zerop st)
                                (rt:make-result-ok
                                 (coalton:call-coalton-function
                                  mk
                                  (ffi:cms-memory-stats-reserved-bytes s)
                                  (ffi:cms-memory-stats-committed-bytes s)
                                  (ffi:cms-memory-stats-active-payload-bytes s)
                                  (ffi:cms-memory-stats-active-backing-bytes s)
                                  (ffi:cms-memory-stats-active-allocations s)
                                  (ffi:cms-memory-stats-rejected-allocations s)
                                  (ffi:cms-memory-stats-cms-prepared-demand-bytes s)
                                  (ffi:cms-memory-stats-shortcode-demand-bytes s)
                                  (ffi:cms-memory-stats-registered-resources s)
                                  (ffi:cms-memory-stats-pending-capability-calls s)
                                  (ffi:cms-memory-stats-prepared s)))
                                (rt:make-result-err st))))))))

  (declare cms-platform-configure ((eff:HasCms :r) => CmsPlatformConfig -> (eff:Effect :r CmsError Unit)))
  (define (cms-platform-configure cfg)
    (let ((csrf-f (cms-platform-config-csrf-field-name cfg))
          (bp     (cms-platform-config-default-base-path cfg))
          (dt     (cms-platform-config-default-dashboard-title cfg))
          (uk     (cms-platform-config-unauthorized-message-key cfg))
          (fk     (cms-platform-config-forbidden-message-key cfg))
          (wk     (cms-platform-config-freshness-week-secs cfg))
          (mo     (cms-platform-config-freshness-month-secs cfg))
          (rm     (cms-route-mode->u32 (cms-platform-config-route-mode cfg)))
          (ps     (cms-platform-config-default-page-size cfg))
          (mfv    (cms-platform-config-max-filter-values cfg))
          (mqs    (cms-platform-config-max-query-segments cfg)))
      (%cms-ffi "cms-platform-configure"
        (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw csrf-f bp dt uk fk wk mo rm ps mfv mqs)
                       (rt:ffi-status
                        (ffi:cms-platform-configure
                         rt-raw
                         (ffi:make-cms-platform-config
                          :csrf-field-name csrf-f :default-base-path bp
                          :default-dashboard-title dt :unauthorized-message-key uk
                          :forbidden-message-key fk :freshness-week-secs wk
                          :freshness-month-secs mo :route-mode rm
                          :default-page-size ps :max-filter-values mfv
                          :max-query-segments mqs))))))))

  (declare cms-access-check-resource ((eff:HasCms :r) => CmsAccessCheckRequest -> (eff:Effect :r CmsError CmsAccessDecision)))
  (define (cms-access-check-resource req)
    (let ((kind   (cms-access-check-request-kind req))
          (uid    (cms-access-check-request-user-id req))
          (perms  (cms-access-check-request-granted-permissions req))
          (subc   (cms-access-check-request-submitted-csrf req))
          (expc   (cms-access-check-request-expected-csrf req))
          (erev   (cms-access-check-request-expected-revision req))
          (orev   (cms-access-check-request-observed-revision req))
          (act    (cms-access-action->u32 (cms-access-check-request-action req)))
          (authed (cms-access-check-request-is-authenticated? req))
          (mgd    (cms-access-check-request-is-managed? req))
          (rc     (cms-access-check-request-require-csrf? req))
          (flags  (cms-access-check-request-flags req))
          (mk     (the (U32 * U32 * Boolean * Boolean -> CmsAccessDecision)
                       (fn (d-u32 st allow? rcsrf?)
                         (CmsAccessDecision (cms-access-decision-kind-from-u32 d-u32) st allow? rcsrf?)))))
      (%cms-ffi "cms-access-check-resource"
        (fn (rt-raw) (lisp (-> (Result I32 CmsAccessDecision))
                           (rt-raw kind uid perms subc expc erev orev act authed mgd rc flags mk)
                       (cl:multiple-value-bind (st dec)
                           (ffi:cms-access-check-resource
                            rt-raw
                            (ffi:make-cms-access-check-request
                             :kind kind :user-id uid :granted-permissions perms
                             :submitted-csrf subc :expected-csrf expc
                             :expected-revision erev :observed-revision orev
                             :action act :is-authenticated authed :is-managed mgd
                             :require-csrf rc :flags flags))
                         (cl:if (cl:zerop st)
                                (rt:make-result-ok
                                 (coalton:call-coalton-function
                                  mk
                                  (ffi:cms-access-decision-decision dec)
                                  (ffi:cms-access-decision-http-status dec)
                                  (cl:if (ffi:cms-access-decision-allowed dec) coalton:True coalton:False)
                                  (cl:if (ffi:cms-access-decision-requires-csrf dec) coalton:True coalton:False)))
                                (rt:make-result-err st))))))))

  (declare cms-dashboard-filter-resources ((eff:HasCms :r) => CmsDashboardFilterRequest -> (eff:Effect :r CmsError String)))
  (define (cms-dashboard-filter-resources req)
    (let ((uid   (cms-dashboard-filter-request-user-id req))
          (perms (cms-dashboard-filter-request-granted-permissions req))
          (loc   (cms-dashboard-filter-request-locale req))
          (bp    (cms-dashboard-filter-request-base-path req))
          (now   (cms-dashboard-filter-request-now-unix-secs req))
          (auth? (cms-dashboard-filter-request-is-authenticated? req)))
      (%cms-ffi "cms-dashboard-filter-resources"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw uid perms loc bp now auth?)
                       (rt:ffi-result
                        (ffi:cms-dashboard-filter-resources
                         rt-raw
                         (ffi:make-cms-dashboard-filter-request
                          :user-id uid :granted-permissions perms :locale loc
                          :base-path bp :now-unix-secs now :is-authenticated auth?))))))))

  (declare cms-validate-action-multi ((eff:HasCms :r) => String * String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-validate-action-multi kind action payload)
    (do
      (payload-json <- (%cms-encode-json payload))
      (%cms-ffi "cms-validate-action-multi"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind action payload-json)
                       (rt:ffi-result (ffi:cms-validate-action-multi rt-raw kind action payload-json :capacity 0)))))))

  (declare cms-validate-relations-v2 ((eff:HasCms :r) => String * String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-validate-relations-v2 kind relation-name payload)
    (do
      (payload-json <- (%cms-encode-json payload))
      (%cms-ffi "cms-validate-relations-v2"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind relation-name payload-json)
                       (rt:ffi-result (ffi:cms-validate-relations-v2 rt-raw kind relation-name payload-json :capacity 0)))))))

  (declare cms-route-set-resolve ((eff:HasCms :r) => CmsRouteResolveRequest -> (eff:Effect :r CmsError String)))
  (define (cms-route-set-resolve req)
    (let ((kind (cms-route-resolve-request-kind req))
          (surf (cms-route-resolve-request-surface req))
          (rid  (cms-route-resolve-request-record-id req))
          (bp   (cms-route-resolve-request-base-path req))
          (loc  (cms-route-resolve-request-locale req))
          (rm   (cms-route-mode->u32 (cms-route-resolve-request-route-mode req)))
          (mv?  (cms-route-resolve-request-manage-view? req)))
      (do
        (eff:require (or (eff:str-empty? rid) (cms-id-segment-safe? rid))
                     (CmsInvalidArg "cms-route-set-resolve: unsafe record-id rejected by ACL2 cms-dom-id-segment-safe-p"))
        (%cms-ffi "cms-route-set-resolve"
          (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind surf rid bp loc rm mv?)
                         (rt:ffi-result
                          (ffi:cms-route-set-resolve
                           rt-raw
                           (ffi:make-cms-route-resolve-request
                            :kind kind :surface surf :record-id rid :base-path bp
                            :locale loc :route-mode rm :manage-view mv?)))))))))

  (declare cms-execute-command-checked ((eff:HasCms :r) => String * String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-execute-command-checked kind action payload)
    (do
      (payload-json <- (%cms-encode-json payload))
      (%cms-ffi "cms-execute-command-checked"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind action payload-json)
                       (rt:ffi-result (ffi:cms-execute-command-checked rt-raw kind action payload-json :capacity 0)))))))

  (declare cms-mutate-relations ((eff:HasCms :r) => String * String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-mutate-relations kind relation-name payload)
    (do
      (payload-json <- (%cms-encode-json payload))
      (%cms-ffi "cms-mutate-relations"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind relation-name payload-json)
                       (rt:ffi-result (ffi:cms-mutate-relations rt-raw kind relation-name payload-json :capacity 0)))))))

  (declare cms-media-promote-hero ((eff:HasCms :r) => eff:JsonValue * String -> (eff:Effect :r CmsError String)))
  (define (cms-media-promote-hero attachments asset-id)
    (do
      (eff:require (not (eff:str-blank? asset-id))
                   (CmsInvalidArg "cms-media-promote-hero: asset-id must not be empty"))
      (att-json <- (%cms-encode-json attachments))
      (%cms-ffi "cms-media-promote-hero"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw att-json asset-id)
                       (rt:ffi-result (ffi:cms-media-promote-hero rt-raw att-json asset-id :capacity 0)))))))

  (declare cms-media-validate-upload ((eff:HasCms :r) => CmsMediaUploadSpec -> (eff:Effect :r CmsError String)))
  (define (cms-media-validate-upload spec)
    (let ((fname (cms-media-upload-spec-filename spec))
          (ct    (cms-media-upload-spec-content-type spec))
          (url   (cms-media-upload-spec-url spec))
          (kd    (cms-media-upload-spec-kind spec))
          (sk    (cms-media-upload-spec-source-kind spec))
          (pr    (cms-media-upload-spec-provider spec))
          (sz    (cms-media-upload-spec-size-bytes spec))
          (mx    (cms-media-upload-spec-max-bytes spec)))
      (%cms-ffi "cms-media-validate-upload"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw fname ct url kd sk pr sz mx)
                       (rt:ffi-result
                        (ffi:cms-media-validate-upload
                         rt-raw
                         (ffi:make-cms-media-upload-spec
                          :filename fname :content-type ct :url url :kind kd
                          :source-kind sk :provider pr :size-bytes sz :max-bytes mx))))))))

  (declare cms-media-picker-query ((eff:HasCms :r) => CmsMediaPickerQuery -> (eff:Effect :r CmsError String)))
  (define (cms-media-picker-query q)
    (let ((sr  (cms-media-picker-query-search q))
          (kd  (cms-media-picker-query-kind q))
          (st  (cms-media-picker-query-status q))
          (so  (cms-media-picker-query-sort q))
          (lim (cms-media-picker-query-limit q))
          (off (cms-media-picker-query-offset q)))
      (%cms-ffi "cms-media-picker-query"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw sr kd st so lim off)
                       (rt:ffi-result
                        (ffi:cms-media-picker-query
                         rt-raw
                         (ffi:make-cms-media-picker-query
                          :search sr :kind kd :status st :sort so
                          :limit lim :offset off))))))))

  (declare cms-form-evaluate ((eff:HasCms :r) => String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-form-evaluate kind payload)
    (do
      (payload-json <- (%cms-encode-json payload))
      (%cms-ffi "cms-form-evaluate"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind payload-json)
                       (rt:ffi-result (ffi:cms-form-evaluate rt-raw kind payload-json :capacity 0)))))))

  (declare cms-authoring-translate-key ((eff:HasCms :r) => String * String * String -> (eff:Effect :r CmsError String)))
  (define (cms-authoring-translate-key kind locale key)
    (%cms-ffi "cms-authoring-translate-key"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind locale key)
                     (rt:ffi-result (ffi:cms-authoring-translate-key rt-raw 0 kind locale key :capacity 0))))))

  (declare cms-render-shortcodes-prepared ((eff:HasCms :r) => eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-render-shortcodes-prepared payload)
    (do
      (payload-json <- (%cms-encode-json payload))
      (%cms-ffi "cms-render-shortcodes-prepared"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw payload-json)
                       (rt:ffi-result (ffi:cms-render-shortcodes-prepared rt-raw payload-json :capacity 0)))))))

  (declare cms-dashboard-summary ((eff:HasCms :r) => CmsDashboardFilterRequest -> (eff:Effect :r CmsError String)))
  (define (cms-dashboard-summary req)
    (let ((uid   (cms-dashboard-filter-request-user-id req))
          (perms (cms-dashboard-filter-request-granted-permissions req))
          (loc   (cms-dashboard-filter-request-locale req))
          (bp    (cms-dashboard-filter-request-base-path req))
          (now   (cms-dashboard-filter-request-now-unix-secs req))
          (auth? (cms-dashboard-filter-request-is-authenticated? req)))
      (%cms-ffi "cms-dashboard-summary"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw uid perms loc bp now auth?)
                       (rt:ffi-result
                        (ffi:cms-dashboard-summary
                         rt-raw
                         (ffi:make-cms-dashboard-filter-request
                          :user-id uid :granted-permissions perms :locale loc
                          :base-path bp :now-unix-secs now :is-authenticated auth?)))))))))
