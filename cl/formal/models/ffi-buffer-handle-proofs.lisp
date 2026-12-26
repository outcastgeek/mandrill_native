;;;; cl/formal/models/ffi-buffer-handle-proofs.lisp
;;;;
;;;; Domain 9 Inductive Proofs over `cl/formal/kernels/ffi-buffer-handle-kernel.lisp`:
;;;; - Universal two-phase output buffer sizing ALWAYS terminates in <= 2 calls with exact N bytes
;;;; - Non-destructive `finish` retains handle on `MemoryUnderbudget` and succeeds + consumes on retry #2
;;;; - Explicit proof of the unguarded mutating-endpoint retry hazard (2 DB mutations on cap=0!)
;;;; - Pre-checked mutating-endpoint guard (`require_writable_out_buf`) enforces <= 1 mutation (0 on null/zero cap)
;;;; - `HtmlSink` checkpoint + arbitrary writes + rollback restores exact `(byte-len, pending=nil)`
;;;; - Linear handle slab enforces zero use-after-consume/release and isolates all sibling handles
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/ffi-buffer-handle-kernel")

;;; Local slab helper lemmas --------------------------------------------------

(local
 (defthm slab-get-of-slab-put-same
   (implies (and (posp id)
                 (mandrill-formal-kernels::html-sink-rec-p rec)
                 (mandrill-formal-kernels::sink-slab-p slab))
            (equal (mandrill-formal-kernels::slab-get
                    id
                    (mandrill-formal-kernels::slab-put id rec slab))
                   rec))))

(local
 (defthm slab-get-of-slab-put-other
   (implies (and (posp id) (posp other) (not (equal id other)))
            (equal (mandrill-formal-kernels::slab-get
                    other
                    (mandrill-formal-kernels::slab-put id rec slab))
                   (mandrill-formal-kernels::slab-get other slab)))))

(local
 (defthm slab-get-of-slab-remove-same
   (equal (mandrill-formal-kernels::slab-get
           id
           (mandrill-formal-kernels::slab-remove id slab))
          nil)))

(local
 (defthm slab-get-of-slab-remove-other
   (implies (not (equal id other))
            (equal (mandrill-formal-kernels::slab-get
                    other
                    (mandrill-formal-kernels::slab-remove id slab))
                   (mandrill-formal-kernels::slab-get other slab)))))

;;; ===========================================================================
;;; Mandatory Domain 9 Theorems 1–6
;;; ===========================================================================

;; Theorem 1: Two-phase buffer sizing ALWAYS succeeds in <= 2 calls copying exact `src-len` bytes.
(defthm two-phase-read-terminates-in-at-most-two-calls
  (implies (and (natp src-len)
                (natp init-cap))
           (let ((res (mandrill-formal-kernels::two-phase-read-driver src-len init-cap)))
             (and (equal (nth 0 res) :ok)
                  (<= (nth 1 res) 2)
                  (equal (nth 2 res) src-len)))))

;; Theorem 2: Non-destructive `html-sink-finish-step` retains handle on `out-cap < need`
;; so retry #2 with `out-cap = required-len` succeeds and consumes the handle linearly.
(defthm non-destructive-finish-retains-handle-and-succeeds-on-retry
  (implies (and (posp id)
                (natp init-cap)
                (mandrill-formal-kernels::sink-slab-p slab)
                (mandrill-formal-kernels::slab-get id slab)
                (< init-cap (mandrill-formal-kernels::sink-byte-len
                             (mandrill-formal-kernels::slab-get id slab))))
           (let* ((r1 (mandrill-formal-kernels::html-sink-finish-step id init-cap slab))
                  (st1 (nth 0 r1))
                  (req (nth 1 r1))
                  (slab1 (nth 2 r1))
                  (r2 (mandrill-formal-kernels::html-sink-finish-step id req slab1))
                  (st2 (nth 0 r2))
                  (got (nth 1 r2))
                  (slab2 (nth 2 r2)))
             (and (equal st1 :memory-underbudget)
                  (equal slab1 slab)
                  (equal st2 :ok)
                  (equal got req)
                  (equal (mandrill-formal-kernels::slab-get id slab2) nil)))))

;; Theorem 3: Explicit proof of the unguarded mutating-endpoint retry hazard
;; (`cap < need` causes 2 side-effecting DB mutations!).
(defthm unguarded-mutating-call-causes-duplicate-mutation-on-underbudget
  (implies (and (posp need-len)
                (natp init-cap)
                (< init-cap need-len))
           (equal (nth 1 (mandrill-formal-kernels::unguarded-mutating-two-phase-calls
                          need-len init-cap))
                  2)))

;; Theorem 4: Pre-checked mutating guard (`require_writable_out_buf`) executes 0 mutations
;; on null/zero-cap probe calls and strictly <= 1 mutation across ALL inputs.
(defthm prechecked-mutating-call-never-mutates-on-zero-cap-and-at-most-once
  (implies (and (posp need-len)
                (booleanp ptr-ok)
                (natp cap)
                (booleanp len-ok))
           (let ((res (mandrill-formal-kernels::prechecked-mutating-ffi-call
                       need-len ptr-ok cap len-ok)))
             (and (<= (nth 1 res) 1)
                  (implies (or (not len-ok) (not ptr-ok) (equal cap 0))
                           (and (equal (nth 0 res) :invalid-arg)
                                (equal (nth 1 res) 0)))))))

;; Theorem 5: `HtmlSink` checkpoint -> write -> rollback restores exact `(byte-len, pending=nil)`,
;; and rolling back past current length fails `:invalid-arg` without modifying the sink.
(defthm html-sink-checkpoint-rollback-exact-restoration
  (implies (and (posp id)
                (natp add-bytes)
                (booleanp open-tag-p)
                (mandrill-formal-kernels::sink-slab-p slab)
                (mandrill-formal-kernels::slab-get id slab))
           (let* ((cp-res (mandrill-formal-kernels::html-sink-checkpoint-step id slab))
                  (cp     (nth 1 cp-res))
                  (slab1  (nth 2 cp-res))
                  (w-res  (mandrill-formal-kernels::html-sink-write-bytes id add-bytes open-tag-p slab1))
                  (slab2  (nth 1 w-res))
                  (rb-res (mandrill-formal-kernels::html-sink-rollback-step id cp slab2))
                  (slab3  (nth 1 rb-res))
                  (rec3   (mandrill-formal-kernels::slab-get id slab3)))
             (and (equal (nth 0 cp-res) :ok)
                  (equal (nth 0 rb-res) :ok)
                  (equal (mandrill-formal-kernels::sink-byte-len rec3) cp)
                  (equal (mandrill-formal-kernels::sink-pending-p rec3) nil)))))

(defthm html-sink-rollback-past-end-rejected-unchanged
  (implies (and (posp id)
                (natp bad-cp)
                (mandrill-formal-kernels::sink-slab-p slab)
                (mandrill-formal-kernels::slab-get id slab)
                (> bad-cp (mandrill-formal-kernels::sink-byte-len
                           (mandrill-formal-kernels::slab-get id slab))))
           (let ((rb (mandrill-formal-kernels::html-sink-rollback-step id bad-cp slab)))
             (and (equal (nth 0 rb) :invalid-arg)
                  (equal (nth 1 rb) slab)))))

;; Theorem 6: Linear handle slab — after release or fitting finish, any subsequent
;; write/finish/release on `id` fails `:not-found` and leaves all sibling handles untouched.
(defthm linear-handle-slab-no-use-after-release-and-sibling-isolation
  (implies (and (posp id)
                (posp other)
                (not (equal id other))
                (natp add-bytes)
                (natp out-cap)
                (booleanp open-tag-p)
                (mandrill-formal-kernels::sink-slab-p slab))
           (let* ((rel   (mandrill-formal-kernels::html-sink-release-step id slab))
                  (slab1 (nth 1 rel)))
             (and (equal (nth 0 (mandrill-formal-kernels::html-sink-write-bytes
                                 id add-bytes open-tag-p slab1))
                         :not-found)
                  (equal (nth 0 (mandrill-formal-kernels::html-sink-finish-step
                                 id out-cap slab1))
                         :not-found)
                  (equal (nth 0 (mandrill-formal-kernels::html-sink-release-step
                                 id slab1))
                         :not-found)
                  (equal (mandrill-formal-kernels::slab-get other slab1)
                         (mandrill-formal-kernels::slab-get other slab))))))
