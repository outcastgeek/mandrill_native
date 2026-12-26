;;;; cl/formal/kernels/json-codec-kernel.lisp
;;;;
;;;; Domain 17: Guard-verified pure ANSI-CL JSON writer & binary TLV codec kernel:
;;;; 1. `JsonWriter` linear container-stack / depth / byte-budget state machine
;;;;    (`json-writer-step` for `:begin-obj`, `:end-obj`, `:begin-arr`, `:end-arr`,
;;;;    `:key`, `:scalar`, `:finish` — rejects post-finish mutations with `:closed`,
;;;;    rejects mismatched close & dangling keys, enforces `depth <= max-depth`
;;;;    and `bytes <= max-bytes`).
;;;; 2. Bounds-checked binary TLV decoder validator matching `cl/effect/json-codec.lisp`
;;;;    & `crates/mandrill_runtime/src/effect_ops.rs` wire tags `0..6`:
;;;;    - `tlv-check-slice-bounds`: overflow-free `pos + needed <= total-len` check
;;;;    - `tlv-validate-buffer`: fuel/depth-bounded structural validator proving
;;;;      every slice read `pos..pos+n` is strictly within `0..len` and depth `<= max-depth`
;;;;      before CL decodes.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `cl/formal/mandrill-formal-kernels.asd` with
;;;; ZERO ACL2 runtime packages loaded.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; ===========================================================================
;;; Part 1: `JsonWriter` Linear Container-Stack / Depth / Byte-Budget Kernel
;;; ===========================================================================

(defun json-writer-phase-p (p)
  (declare (xargs :guard t :verify-guards t))
  (if (or (eq p :open) (eq p :finished)) t nil))

(defun json-writer-frame-p (f)
  "Open container frame on `JsonWriter` stack:
- `:arr`: inside a JSON array
- `:obj-expect-key`: inside a JSON object expecting `:key` or `:end-obj`
- `:obj-expect-val`: inside a JSON object right after `:key`, expecting a value"
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal f '(:arr :obj-expect-key :obj-expect-val)) t nil))

(defun json-writer-stack-p (stk)
  (declare (xargs :guard t :verify-guards t))
  (if (atom stk)
      (null stk)
    (and (json-writer-frame-p (car stk))
         (json-writer-stack-p (cdr stk)))))

(defun json-writer-state-p (st)
  "6-tuple `(list phase stack root-written-p bytes-emitted max-bytes max-depth)`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp st)
       (equal (len st) 6)
       (json-writer-phase-p (nth 0 st))
       (json-writer-stack-p (nth 1 st))
       (booleanp (nth 2 st))
       (natp (nth 3 st))
       (posp (nth 4 st))
       (posp (nth 5 st))
       (<= (nth 3 st) (nth 4 st))
       (<= (len (nth 1 st)) (nth 5 st))
       (if (eq (nth 0 st) :finished)
           (and (null (nth 1 st))
                (nth 2 st))
         t)))

(defun initial-json-writer-state (max-bytes max-depth)
  "Construct an open `JsonWriter` state with positive `max-bytes` and `max-depth`.
Returns `(:ok state)` or `(:err :invalid-config)`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (posp max-bytes) (posp max-depth))
      (list :ok (list :open nil nil 0 max-bytes max-depth))
    (list :err :invalid-config)))

(defun json-writer-phase (st)
  (declare (xargs :guard (json-writer-state-p st) :verify-guards t))
  (nth 0 st))

(defun json-writer-stack (st)
  (declare (xargs :guard (json-writer-state-p st) :verify-guards t))
  (nth 1 st))

(defun json-writer-root-written-p (st)
  (declare (xargs :guard (json-writer-state-p st) :verify-guards t))
  (nth 2 st))

(defun json-writer-bytes (st)
  (declare (xargs :guard (json-writer-state-p st) :verify-guards t))
  (nth 3 st))

(defun json-writer-max-bytes (st)
  (declare (xargs :guard (json-writer-state-p st) :verify-guards t))
  (nth 4 st))

(defun json-writer-max-depth (st)
  (declare (xargs :guard (json-writer-state-p st) :verify-guards t))
  (nth 5 st))

(defun json-writer-depth (st)
  (declare (xargs :guard (json-writer-state-p st) :verify-guards t))
  (len (nth 1 st)))

(defun jw-can-accept-value-p (stk root-p)
  "True iff the current grammar position accepts a JSON value (`:scalar`, `:begin-obj`, `:begin-arr`)."
  (declare (xargs :guard (and (json-writer-stack-p stk) (booleanp root-p)) :verify-guards t))
  (cond
    ((atom stk) (not root-p))
    ((eq (car stk) :arr) t)
    ((eq (car stk) :obj-expect-val) t)
    (t nil)))

(defun jw-stack-after-value-slot (stk)
  "If the top container was `:obj-expect-val`, flip it to `:obj-expect-key` once its value begins."
  (declare (xargs :guard (json-writer-stack-p stk) :verify-guards t))
  (if (and (consp stk) (eq (car stk) :obj-expect-val))
      (cons :obj-expect-key (cdr stk))
    stk))

(defun json-writer-step (st op add-bytes)
  "Execute one linear `JsonWriter` operation (`op` in
`:begin-obj`, `:end-obj`, `:begin-arr`, `:end-arr`, `:key`, `:scalar`, `:finish`)
with byte cost `add-bytes`.
Returns `(:ok next-state)` or `(:err reason state)`.
- Post-finish mutations ALWAYS return `(:err :closed state)`.
- Enforces balanced containers, key-before-value in objects, `depth <= max-depth`,
  and `bytes <= max-bytes`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (and (json-writer-state-p st) (natp add-bytes)))
     (list :err :invalid-arg st))
    ((eq (json-writer-phase st) :finished)
     (list :err :closed st))
    (t
     (let* ((stk     (json-writer-stack st))
            (root-p  (json-writer-root-written-p st))
            (bytes   (json-writer-bytes st))
            (max-b   (json-writer-max-bytes st))
            (max-d   (json-writer-max-depth st))
            (depth   (len stk))
            (next-b  (+ bytes add-bytes)))
       (cond
         ;; :finish
         ((eq op :finish)
          (cond
            ((consp stk)
             (list :err :unclosed-container st))
            ((not root-p)
             (list :err :incomplete-document st))
            ((> next-b max-b)
             (list :err :byte-budget-exceeded st))
            (t
             (list :ok (list :finished nil t next-b max-b max-d)))))
         ;; :begin-obj
         ((eq op :begin-obj)
          (cond
            ((not (jw-can-accept-value-p stk root-p))
             (list :err (if (atom stk) :root-already-written :expected-object-key) st))
            ((> (+ depth 1) max-d)
             (list :err :depth-limit-exceeded st))
            ((> next-b max-b)
             (list :err :byte-budget-exceeded st))
            (t
             (list :ok (list :open
                             (cons :obj-expect-key (jw-stack-after-value-slot stk))
                             t next-b max-b max-d)))))
         ;; :begin-arr
         ((eq op :begin-arr)
          (cond
            ((not (jw-can-accept-value-p stk root-p))
             (list :err (if (atom stk) :root-already-written :expected-object-key) st))
            ((> (+ depth 1) max-d)
             (list :err :depth-limit-exceeded st))
            ((> next-b max-b)
             (list :err :byte-budget-exceeded st))
            (t
             (list :ok (list :open
                             (cons :arr (jw-stack-after-value-slot stk))
                             t next-b max-b max-d)))))
         ;; :scalar
         ((eq op :scalar)
          (cond
            ((not (jw-can-accept-value-p stk root-p))
             (list :err (if (atom stk) :root-already-written :expected-object-key) st))
            ((> (+ depth 1) max-d)
             (list :err :depth-limit-exceeded st))
            ((> next-b max-b)
             (list :err :byte-budget-exceeded st))
            (t
             (list :ok (list :open
                             (jw-stack-after-value-slot stk)
                             t next-b max-b max-d)))))
         ;; :key
         ((eq op :key)
          (cond
            ((or (atom stk) (not (eq (car stk) :obj-expect-key)))
             (list :err :key-not-expected st))
            ((> next-b max-b)
             (list :err :byte-budget-exceeded st))
            (t
             (list :ok (list :open
                             (cons :obj-expect-val (cdr stk))
                             root-p next-b max-b max-d)))))
         ;; :end-obj
         ((eq op :end-obj)
          (cond
            ((or (atom stk) (not (eq (car stk) :obj-expect-key)))
             (list :err :mismatched-close st))
            ((> next-b max-b)
             (list :err :byte-budget-exceeded st))
            (t
             (list :ok (list :open (cdr stk) root-p next-b max-b max-d)))))
         ;; :end-arr
         ((eq op :end-arr)
          (cond
            ((or (atom stk) (not (eq (car stk) :arr)))
             (list :err :mismatched-close st))
            ((> next-b max-b)
             (list :err :byte-budget-exceeded st))
            (t
             (list :ok (list :open (cdr stk) root-p next-b max-b max-d)))))
         (t
          (list :err :unknown-op st)))))))

;;; ===========================================================================
;;; Part 2: Bounds-Checked Binary TLV Validator (`cl/effect/json-codec.lisp`)
;;; ===========================================================================

(defun tlv-tag-null   () (declare (xargs :guard t :verify-guards t)) 0)
(defun tlv-tag-bool   () (declare (xargs :guard t :verify-guards t)) 1)
(defun tlv-tag-int    () (declare (xargs :guard t :verify-guards t)) 2)
(defun tlv-tag-float  () (declare (xargs :guard t :verify-guards t)) 3)
(defun tlv-tag-string () (declare (xargs :guard t :verify-guards t)) 4)
(defun tlv-tag-array  () (declare (xargs :guard t :verify-guards t)) 5)
(defun tlv-tag-object () (declare (xargs :guard t :verify-guards t)) 6)

(defun tlv-byte-p (b)
  (declare (xargs :guard t :verify-guards t))
  (and (natp b) (<= b 255)))

(defun tlv-byte-list-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (tlv-byte-p (car xs))
         (tlv-byte-list-p (cdr xs)))))

(defun tlv-check-slice-bounds (pos needed total-len)
  "Overflow-safe bounds check verifying `0 <= pos`, `0 <= needed`, `pos <= total-len`,
and `pos + needed <= total-len` (computed via `needed <= total-len - pos`)."
  (declare (xargs :guard t :verify-guards t))
  (if (and (natp pos)
           (natp needed)
           (natp total-len)
           (<= pos total-len)
           (<= needed (- total-len pos)))
      t
    nil))

(local
 (defthm tlv-true-listp-of-byte-list
   (implies (tlv-byte-list-p xs)
            (true-listp xs))))

(local
 (defthm tlv-byte-p-of-nth
   (implies (and (tlv-byte-list-p xs)
                 (natp i)
                 (< i (len xs)))
            (tlv-byte-p (nth i xs)))))

(local
 (defthm tlv-byte-list-p-of-nthcdr
   (implies (and (tlv-byte-list-p xs) (natp n))
            (tlv-byte-list-p (nthcdr n xs)))))

(local
 (defthm tlv-len-of-nthcdr
   (implies (and (true-listp xs) (natp n))
            (equal (len (nthcdr n xs))
                   (if (<= n (len xs))
                       (- (len xs) n)
                     0)))))

(local
 (defthm tlv-byte-p-first-4
   (implies (and (tlv-byte-list-p xs) (>= (len xs) 4))
            (and (consp xs)
                 (consp (cdr xs))
                 (consp (cddr xs))
                 (consp (cdddr xs))
                 (tlv-byte-p (car xs))
                 (tlv-byte-p (cadr xs))
                 (tlv-byte-p (caddr xs))
                 (tlv-byte-p (cadddr xs))))
   :hints (("Goal" :expand ((len xs)
                            (len (cdr xs))
                            (len (cddr xs))
                            (len (cdddr xs))
                            (tlv-byte-list-p xs)
                            (tlv-byte-list-p (cdr xs))
                            (tlv-byte-list-p (cddr xs))
                            (tlv-byte-list-p (cdddr xs)))))))

(defun tlv-decode-u32-le-list (xs)
  "Decode an unsigned 32-bit little-endian integer from the first 4 bytes of `xs`."
  (declare (xargs :guard (and (tlv-byte-list-p xs) (>= (len xs) 4))
                  :verify-guards t))
  (+ (car xs)
     (* 256 (cadr xs))
     (* 65536 (caddr xs))
     (* 16777216 (cadddr xs))))

(local
 (defthm tlv-natp-of-decode-u32
   (implies (and (tlv-byte-list-p xs) (>= (len xs) 4))
            (natp (tlv-decode-u32-le-list xs)))
   :rule-classes (:rewrite :type-prescription)))

(defun tlv-work-item-p (it)
  "Worklist item for tail-recursive TLV structural validation:
- `(:val depth)` — validate 1 TLV value at nesting `depth` (`posp`)
- `(:arr-rest count depth)` — validate `count` remaining array elements at `depth`
- `(:obj-rest count depth)` — validate `count` remaining `(key, value)` object pairs at `depth`"
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp it)
       (or (and (equal (len it) 2)
                (eq (nth 0 it) :val)
                (posp (nth 1 it)))
           (and (equal (len it) 3)
                (or (eq (nth 0 it) :arr-rest)
                    (eq (nth 0 it) :obj-rest))
                (natp (nth 1 it))
                (posp (nth 2 it))))))

(defun tlv-work-list-p (wl)
  (declare (xargs :guard t :verify-guards t))
  (if (atom wl)
      (null wl)
    (and (tlv-work-item-p (car wl))
         (tlv-work-list-p (cdr wl)))))

(defun tlv-validate-work (work rest pos total-len max-depth fuel)
  "Fuel- and depth-bounded tail-recursive validator over binary TLV byte stream `rest`
at offset `pos` of `total-len`. Every single byte/slice read is guarded by
`tlv-check-slice-bounds` before advancing."
  (declare (xargs :guard (and (tlv-work-list-p work)
                              (tlv-byte-list-p rest)
                              (natp pos)
                              (natp total-len)
                              (<= pos total-len)
                              (equal (len rest) (- total-len pos))
                              (posp max-depth)
                              (natp fuel))
                  :measure (nfix fuel)
                  :verify-guards t))
  (cond
    ((atom work)
     (list :ok pos))
    ((not (posp fuel))
     (list :err :fuel-exhausted pos))
    (t
     (let* ((item (car work))
            (tail (cdr work))
            (kind (nth 0 item)))
       (cond
         ;; Case 1: Validate one TLV value at `depth`
         ((eq kind :val)
          (let ((depth (nth 1 item)))
            (cond
              ((> depth max-depth)
               (list :err :max-depth-exceeded pos))
              ((not (tlv-check-slice-bounds pos 1 total-len))
               (list :err :truncated pos))
              (t
               (let ((tag   (car rest))
                     (rest1 (cdr rest))
                     (pos1  (+ pos 1)))
                 (cond
                   ;; 0: null (0 payload bytes)
                   ((equal tag (tlv-tag-null))
                    (tlv-validate-work tail rest1 pos1 total-len max-depth (- fuel 1)))
                   ;; 1: bool (1 payload byte)
                   ((equal tag (tlv-tag-bool))
                    (if (not (tlv-check-slice-bounds pos1 1 total-len))
                        (list :err :truncated pos1)
                      (tlv-validate-work tail (cdr rest1) (+ pos1 1) total-len max-depth (- fuel 1))))
                   ;; 2: i64 LE (8 payload bytes) | 3: f64 LE (8 payload bytes)
                   ((or (equal tag (tlv-tag-int))
                        (equal tag (tlv-tag-float)))
                    (if (not (tlv-check-slice-bounds pos1 8 total-len))
                        (list :err :truncated pos1)
                      (tlv-validate-work tail (nthcdr 8 rest1) (+ pos1 8) total-len max-depth (- fuel 1))))
                   ;; 4: string ([slen: u32 LE][slen bytes])
                   ((equal tag (tlv-tag-string))
                    (if (not (tlv-check-slice-bounds pos1 4 total-len))
                        (list :err :truncated pos1)
                      (let* ((slen  (tlv-decode-u32-le-list rest1))
                             (rest2 (nthcdr 4 rest1))
                             (pos2  (+ pos1 4)))
                        (if (not (tlv-check-slice-bounds pos2 slen total-len))
                            (list :err :truncated pos2)
                          (tlv-validate-work tail (nthcdr slen rest2) (+ pos2 slen)
                                             total-len max-depth (- fuel 1))))))
                   ;; 5: array ([count: u32 LE][count values])
                   ((equal tag (tlv-tag-array))
                    (if (not (tlv-check-slice-bounds pos1 4 total-len))
                        (list :err :truncated pos1)
                      (let* ((count (tlv-decode-u32-le-list rest1))
                             (rest2 (nthcdr 4 rest1))
                             (pos2  (+ pos1 4)))
                        (cond
                          ;; Each array element requires at least 1 tag byte
                          ((not (tlv-check-slice-bounds pos2 count total-len))
                           (list :err :truncated pos2))
                          ((equal count 0)
                           (tlv-validate-work tail rest2 pos2 total-len max-depth (- fuel 1)))
                          ((> (+ depth 1) max-depth)
                           (list :err :max-depth-exceeded pos2))
                          (t
                           (tlv-validate-work (cons (list :arr-rest count (+ depth 1)) tail)
                                              rest2 pos2 total-len max-depth (- fuel 1)))))))
                   ;; 6: object ([count: u32 LE][count * ([klen: u32 LE][key bytes][val])])
                   ((equal tag (tlv-tag-object))
                    (if (not (tlv-check-slice-bounds pos1 4 total-len))
                        (list :err :truncated pos1)
                      (let* ((count (tlv-decode-u32-le-list rest1))
                             (rest2 (nthcdr 4 rest1))
                             (pos2  (+ pos1 4)))
                        (cond
                          ;; Each object entry requires at least 4 (klen) + 1 (val tag) = 5 bytes
                          ((not (tlv-check-slice-bounds pos2 (* 5 count) total-len))
                           (list :err :truncated pos2))
                          ((equal count 0)
                           (tlv-validate-work tail rest2 pos2 total-len max-depth (- fuel 1)))
                          ((> (+ depth 1) max-depth)
                           (list :err :max-depth-exceeded pos2))
                          (t
                           (tlv-validate-work (cons (list :obj-rest count (+ depth 1)) tail)
                                              rest2 pos2 total-len max-depth (- fuel 1)))))))
                   (t
                    (list :err :unknown-tag pos))))))))
         ;; Case 2: Remaining array items
         ((eq kind :arr-rest)
          (let ((count (nth 1 item))
                (depth (nth 2 item)))
            (if (equal count 0)
                (tlv-validate-work tail rest pos total-len max-depth (- fuel 1))
              (tlv-validate-work (cons (list :val depth)
                                       (cons (list :arr-rest (- count 1) depth) tail))
                                 rest pos total-len max-depth (- fuel 1)))))
         ;; Case 3: Remaining object (key, value) entries
         (t
          (let ((count (nth 1 item))
                (depth (nth 2 item)))
            (if (equal count 0)
                (tlv-validate-work tail rest pos total-len max-depth (- fuel 1))
              (if (not (tlv-check-slice-bounds pos 4 total-len))
                  (list :err :truncated pos)
                (let* ((klen  (tlv-decode-u32-le-list rest))
                       (rest1 (nthcdr 4 rest))
                       (pos1  (+ pos 4)))
                  (if (not (tlv-check-slice-bounds pos1 klen total-len))
                      (list :err :truncated pos1)
                    (tlv-validate-work (cons (list :val depth)
                                             (cons (list :obj-rest (- count 1) depth) tail))
                                       (nthcdr klen rest1)
                                       (+ pos1 klen)
                                       total-len max-depth (- fuel 1)))))))))))))

(defun tlv-validate-buffer (bytes max-depth)
  "Validate a complete binary JSON TLV byte list `bytes` within `max-depth >= 1`.
Verifies every wire tag `0..6`, every slice read `pos..pos+n <= len(bytes)`,
nesting depth `<= max-depth`, and exact full consumption (no trailing garbage).
Returns `(:ok total-len)` or `(:err reason offset)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (tlv-byte-list-p bytes))
     (list :err :invalid-bytes 0))
    ((not (posp max-depth))
     (list :err :invalid-max-depth 0))
    (t
     (let ((total-len (len bytes)))
       (if (equal total-len 0)
           (list :err :truncated 0)
         (let* ((fuel (+ 1 (* 4 total-len)))
                (res  (tlv-validate-work (list (list :val 1))
                                         bytes 0 total-len max-depth fuel)))
           (cond
             ((not (eq (nth 0 res) :ok))
              res)
             ((not (equal (nth 1 res) total-len))
              (list :err :trailing-bytes (nth 1 res)))
             (t
              (list :ok total-len)))))))))
