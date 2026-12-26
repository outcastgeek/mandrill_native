;;;; cl/formal/kernels/effect-engines-kernel.lisp
;;;;
;;;; Domain 23: Guard-verified pure ANSI-CL kernel for all 8 advanced opt-in
;;;; `crates/effect` engines:
;;;;   1. STM (Transactional Memory) policy & read-set validation
;;;;   2. Persistence (KV CAS & uncertain-outcome retry safety)
;;;;   3. PersistedQueue (claim-generation fencing & settlement transitions)
;;;;   4. RateLimiter (bounded permits & adaptive window bounds)
;;;;   5. Workflow (replay policy & idempotent activity hit predicate)
;;;;   6. Cluster (`ActivationLease` single-owner generation & expiry fencing)
;;;;   7. EventLog (monotonic sequence numbers & permit-gated compaction bounds)
;;;;   8. RPC, Reactivity, Schedule, & Opt-In Zero-Cost Budget validation
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `cl/formal/mandrill-formal-kernels.asd` with
;;;; ZERO ACL2 runtime packages loaded.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; ===========================================================================
;;; 1. Domain 23 Engine Constants (1:1 with `crates/effect` & `mandrill_runtime`)
;;; ===========================================================================

;;; Queue record states

(defun eng-qstate-ready ()
  "PersistedQueue record state tag for `Ready` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun eng-qstate-claimed ()
  "PersistedQueue record state tag for `Claimed` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun eng-qstate-acked ()
  "PersistedQueue record state tag for `Acked` (`2`, terminal)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun eng-qstate-dead-letter ()
  "PersistedQueue record state tag for `DeadLetter` (`3`, terminal)."
  (declare (xargs :guard t :verify-guards t))
  3)

;;; Queue settlement actions

(defun eng-qact-ack ()
  "PersistedQueue settlement action tag for `Ack` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun eng-qact-requeue ()
  "PersistedQueue settlement action tag for `Requeue` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun eng-qact-dead-letter ()
  "PersistedQueue settlement action tag for `DeadLetter` (`2`)."
  (declare (xargs :guard t :verify-guards t))
  2)

;;; Persistence outcome tags

(defun eng-persist-ok ()
  "Persistence CAS outcome tag for `Ok` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun eng-persist-cas-mismatch ()
  "Persistence CAS outcome tag for `CasMismatch` (`1`, safe to retry)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun eng-persist-uncertain ()
  "Persistence CAS outcome tag for `Uncertain` (`2`, NEVER auto-retried)."
  (declare (xargs :guard t :verify-guards t))
  2)

;;; Workflow statuses

(defun eng-wf-running ()
  "Workflow execution status tag for `Running` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun eng-wf-completed ()
  "Workflow execution status tag for `Completed` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun eng-wf-failed ()
  "Workflow execution status tag for `Failed` (`2`)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun eng-wf-compensated ()
  "Workflow execution status tag for `Compensated` (`3`)."
  (declare (xargs :guard t :verify-guards t))
  3)

;;; RPC envelope kinds

(defun eng-rpc-request ()
  "RPC envelope kind tag for `Request` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun eng-rpc-response ()
  "RPC envelope kind tag for `Response` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun eng-rpc-stream-chunk ()
  "RPC envelope kind tag for `StreamChunk` (`2`)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun eng-rpc-stream-end ()
  "RPC envelope kind tag for `StreamEnd` (`3`)."
  (declare (xargs :guard t :verify-guards t))
  3)

(defun eng-rpc-cancel ()
  "RPC envelope kind tag for `Cancel` (`4`)."
  (declare (xargs :guard t :verify-guards t))
  4)

;;; Hydration conflict policies

(defun eng-hydr-keep-local ()
  "Reactivity hydration conflict policy tag for `KeepLocal` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun eng-hydr-prefer-hydrated ()
  "Reactivity hydration conflict policy tag for `PreferHydrated` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun eng-hydr-fail-on-conflict ()
  "Reactivity hydration conflict policy tag for `FailOnConflict` (`2`)."
  (declare (xargs :guard t :verify-guards t))
  2)

;;; ===========================================================================
;;; 2. STM Validators
;;; ===========================================================================

(defun eng-stm-policy-valid-p (max-retries max-read-set max-write-set)
  "Valid STM policy iff `max-retries`, `max-read-set`, and `max-write-set` are all positive integers."
  (declare (xargs :guard t :verify-guards t))
  (and (posp max-retries)
       (posp max-read-set)
       (posp max-write-set)))

(defun eng-stm-read-set-valid-p (observed-ver current-ver)
  "True iff STM read-set entry's observed version matches the store's current version."
  (declare (xargs :guard t :verify-guards t))
  (and (natp observed-ver)
       (natp current-ver)
       (eql observed-ver current-ver)))

;;; ===========================================================================
;;; 3. Persistence / PersistedQueue / RateLimiter Validators & Reducers
;;; ===========================================================================

(defun eng-cas-matches-p (expected-rev current-rev)
  "True iff KV CAS `expected-rev` equals `current-rev` (both natural revisions)."
  (declare (xargs :guard t :verify-guards t))
  (and (natp expected-rev)
       (natp current-rev)
       (eql expected-rev current-rev)))

(defun eng-persist-retry-safe-p (outcome)
  "True iff a persistence write outcome is safe to auto-retry: ONLY `CasMismatch (1)`.
`Uncertain (2)` is NEVER auto-retried; `Ok (0)` is already committed."
  (declare (xargs :guard t :verify-guards t))
  (and (natp outcome)
       (eql outcome (eng-persist-cas-mismatch))))

(defun eng-queue-claim-valid-p (qstate)
  "True iff a PersistedQueue record may be claimed: ONLY when in `Ready (0)` state."
  (declare (xargs :guard t :verify-guards t))
  (and (natp qstate)
       (eql qstate (eng-qstate-ready))))

(defun eng-queue-settle-allowed-p (qstate claim-gen current-gen)
  "True iff a PersistedQueue record may be settled: MUST be `Claimed (1)` and `claim-gen == current-gen`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp qstate)
       (eql qstate (eng-qstate-claimed))
       (natp claim-gen)
       (natp current-gen)
       (eql claim-gen current-gen)))

(defun eng-queue-next-state (action)
  "Transition table for PersistedQueue settlement action:
`0 (ack) -> 2 (Acked)`, `1 (requeue) -> 0 (Ready)`, `2 (dead-letter) -> 3 (DeadLetter)`, else `nil`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((eql action (eng-qact-ack))         (eng-qstate-acked))
    ((eql action (eng-qact-requeue))     (eng-qstate-ready))
    ((eql action (eng-qact-dead-letter)) (eng-qstate-dead-letter))
    (t                                   nil)))

(defun eng-ratelimit-policy-valid-p (limit window-ms)
  "Valid RateLimiter policy iff `limit` and `window-ms` are both positive integers."
  (declare (xargs :guard t :verify-guards t))
  (and (posp limit)
       (posp window-ms)))

(defun eng-ratelimit-admit-p (used limit)
  "True iff RateLimiter admits a new permit: `0 <= used < limit` with positive `limit`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp used)
       (posp limit)
       (< used limit)))

(defun eng-adaptive-window-valid-p (min-limit cur-limit max-limit)
  "True iff adaptive concurrency window satisfies `1 <= min-limit <= cur-limit <= max-limit`."
  (declare (xargs :guard t :verify-guards t))
  (and (posp min-limit)
       (posp cur-limit)
       (posp max-limit)
       (<= min-limit cur-limit)
       (<= cur-limit max-limit)))

;;; ===========================================================================
;;; 4. Workflow / Cluster / EventLog Validators
;;; ===========================================================================

(defun eng-wf-replay-policy-valid-p (max-steps max-history)
  "Valid Workflow replay policy iff `max-steps` and `max-history` are both positive integers."
  (declare (xargs :guard t :verify-guards t))
  (and (posp max-steps)
       (posp max-history)))

(defun eng-wf-activity-idempotent-hit-p (recorded-p)
  "True iff a workflow activity key already has a recorded journal entry (`recorded-p == t`)."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp recorded-p)
       recorded-p))

(defun eng-cluster-lease-valid-p (owner-gen active-gen now-ms expires-ms)
  "True iff Cluster `ActivationLease` is valid for `owner-gen`:
`owner-gen` is positive, matches `active-gen`, and `now-ms < expires-ms`."
  (declare (xargs :guard t :verify-guards t))
  (and (posp owner-gen)
       (posp active-gen)
       (eql owner-gen active-gen)
       (natp now-ms)
       (natp expires-ms)
       (< now-ms expires-ms)))

(defun eng-eventlog-seq-monotonic-p (prev-seq next-seq)
  "True iff EventLog sequence advances strictly by 1: `next-seq == prev-seq + 1`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp prev-seq)
       (natp next-seq)
       (eql next-seq (1+ prev-seq))))

(defun eng-eventlog-compaction-allowed-p (compact-up-to min-retained-seq has-permit-p)
  "True iff EventLog compaction is permitted: requires `has-permit-p == t` and `compact-up-to <= min-retained-seq`."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp has-permit-p)
       has-permit-p
       (natp compact-up-to)
       (natp min-retained-seq)
       (<= compact-up-to min-retained-seq)))

;;; ===========================================================================
;;; 5. RPC / Reactivity / Schedule / Opt-In Zero-Cost Validators
;;; ===========================================================================

(defun eng-rpc-envelope-valid-p (kind version payload-bytes max-payload-bytes)
  "True iff RPC envelope framing is valid:
`kind in 0..4`, `version >= 1`, and `0 <= payload-bytes <= max-payload-bytes`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp kind)
       (<= kind (eng-rpc-cancel))
       (posp version)
       (natp payload-bytes)
       (natp max-payload-bytes)
       (<= payload-bytes max-payload-bytes)))

(defun eng-reactivity-invalidation-step (rev)
  "Monotonically advance reactive revision counter by 1."
  (declare (xargs :guard t :verify-guards t))
  (1+ (nfix rev)))

(defun eng-reactivity-depth-valid-p (depth max-depth)
  "True iff reactive invalidation propagation depth satisfies `0 <= depth <= max-depth` with `max-depth >= 1`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp depth)
       (posp max-depth)
       (<= depth max-depth)))

(defun eng-hydration-policy-valid-p (p)
  "True iff hydration conflict policy `p` is one of `{KeepLocal(0), PreferHydrated(1), FailOnConflict(2)}`."
  (declare (xargs :guard t :verify-guards t))
  (or (eql p (eng-hydr-keep-local))
      (eql p (eng-hydr-prefer-hydrated))
      (eql p (eng-hydr-fail-on-conflict))))

(defun eng-schedule-attempt-allowed-p (attempt max-attempts)
  "True iff `PreparedSchedule` permits attempt `attempt`: `0 <= attempt < max-attempts` with `max-attempts >= 1`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp attempt)
       (posp max-attempts)
       (< attempt max-attempts)))

(defun eng-optin-zero-cost-p (enabled-p allocated-bytes)
  "True iff an opt-in engine obeys zero-cost budgeting: when `enabled-p` is `nil`, `allocated-bytes` MUST be `0`."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp enabled-p)
       (natp allocated-bytes)
       (or enabled-p
           (eql allocated-bytes 0))))
