;;;; cl/formal/kernels/ffi-buffer-handle-kernel.lisp
;;;;
;;;; Domain 9: Guard-verified pure ANSI-CL cross-FFI two-phase buffer sizing
;;;; (`write_out_bytes` / `MemoryUnderbudget`), pre-mutation output buffer guard
;;;; (`require_writable_out_buf`), and linear handle slab (`HtmlSink` checkpoint /
;;;; rollback / non-destructive finish / release) kernel.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `mandrill-formal-kernels.asd`.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; 1. Universal Two-Phase Output Buffer Protocol (`crates/mandrill_runtime/src/ffi.rs`)

(defun write-out-bytes-step (src-len out-ptr-ok-p out-cap out-len-ok-p)
  "Exact model of `ffi::write_out_bytes`.
Returns `(list status reported-len bytes-copied)`."
  (declare (xargs :guard (and (natp src-len)
                              (booleanp out-ptr-ok-p)
                              (natp out-cap)
                              (booleanp out-len-ok-p))
                  :verify-guards t))
  (cond
    ((not out-len-ok-p)      (list :invalid-arg 0 0))
    ((equal src-len 0)       (list :ok 0 0))
    ((< out-cap src-len)     (list :memory-underbudget src-len 0))
    ((not out-ptr-ok-p)      (list :invalid-arg src-len 0))
    (t                       (list :ok src-len src-len))))

(defun two-phase-read-driver (src-len init-cap)
  "Exact model of CL `call-with-resizable-out-string` / `call-with-resizable-out-octets`.
Returns `(list status total-calls bytes-copied)`."
  (declare (xargs :guard (and (natp src-len) (natp init-cap)) :verify-guards t))
  (let* ((r1 (write-out-bytes-step src-len (> init-cap 0) init-cap t))
         (st1 (nth 0 r1))
         (req1 (nth 1 r1))
         (cp1 (nth 2 r1)))
    (if (eq st1 :memory-underbudget)
        (let* ((r2 (write-out-bytes-step src-len (> req1 0) req1 t))
               (st2 (nth 0 r2))
               (cp2 (nth 2 r2)))
          (list st2 2 cp2))
      (list st1 1 cp1))))

;;; 2. Side-Effecting Mutating FFI Call Retry Hazard vs Pre-Checked Guard -----

(defun unguarded-mutating-two-phase-calls (need-len init-cap)
  "Models calling a mutating FFI endpoint WITHOUT pre-checking output buffer capacity:
when `init-cap < need-len`, call #1 mutates DB before failing `:memory-underbudget`,
and retry #2 mutates DB a SECOND time!"
  (declare (xargs :guard (and (posp need-len) (natp init-cap)) :verify-guards t))
  (let* ((mut1 1)
         (r1 (write-out-bytes-step need-len (> init-cap 0) init-cap t)))
    (if (eq (nth 0 r1) :memory-underbudget)
        (let* ((mut2 (+ mut1 1))
               (r2 (write-out-bytes-step need-len t (nth 1 r1) t)))
          (list (nth 0 r2) mut2))
      (list (nth 0 r1) mut1))))

(defun prechecked-mutating-ffi-call (need-len out-ptr-ok-p out-cap out-len-ok-p)
  "Models `ffi::require_writable_out_buf` BEFORE running DB mutation in `c_api_identity.rs`.
Returns `(list status mutation-count)`."
  (declare (xargs :guard (and (posp need-len)
                              (booleanp out-ptr-ok-p)
                              (natp out-cap)
                              (booleanp out-len-ok-p))
                  :verify-guards t))
  (if (or (not out-len-ok-p)
          (not out-ptr-ok-p)
          (equal out-cap 0))
      (list :invalid-arg 0)
    (let ((r (write-out-bytes-step need-len out-ptr-ok-p out-cap out-len-ok-p)))
      (list (nth 0 r) 1))))

;;; 3. Linear Handle Slab & `HtmlSink` Checkpoint/Rollback Model --------------

(defun html-sink-rec-p (rec)
  "3-tuple `(byte-len pending-tag-p max-bytes)` mirroring `html.rs::LiveHtmlSink`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp rec)
       (equal (len rec) 3)
       (natp (nth 0 rec))
       (booleanp (nth 1 rec))
       (natp (nth 2 rec))
       (<= (nth 0 rec) (nth 2 rec))))

(defun make-html-sink-rec (byte-len pending-p max-bytes)
  (declare (xargs :guard (and (natp byte-len) (booleanp pending-p)
                              (natp max-bytes) (<= byte-len max-bytes))
                  :verify-guards t))
  (list byte-len pending-p max-bytes))

(defun sink-byte-len  (r) (declare (xargs :guard (html-sink-rec-p r) :verify-guards t)) (nth 0 r))
(defun sink-pending-p (r) (declare (xargs :guard (html-sink-rec-p r) :verify-guards t)) (nth 1 r))
(defun sink-max-bytes (r) (declare (xargs :guard (html-sink-rec-p r) :verify-guards t)) (nth 2 r))

(defun sink-slab-p (slab)
  (declare (xargs :guard t :verify-guards t))
  (if (atom slab)
      (null slab)
    (and (consp (car slab))
         (posp (caar slab))
         (html-sink-rec-p (cdar slab))
         (sink-slab-p (cdr slab)))))

(defun slab-get (id slab)
  (declare (xargs :guard (and (posp id) (sink-slab-p slab)) :verify-guards t))
  (cond
    ((atom slab) nil)
    ((equal (caar slab) id) (cdar slab))
    (t (slab-get id (cdr slab)))))

(local
 (defthm html-sink-rec-p-of-slab-get
   (implies (and (posp id) (sink-slab-p slab) (slab-get id slab))
            (html-sink-rec-p (slab-get id slab)))))

(defun slab-put (id rec slab)
  (declare (xargs :guard (and (posp id) (html-sink-rec-p rec) (sink-slab-p slab))
                  :verify-guards t))
  (cond
    ((atom slab) (list (cons id rec)))
    ((equal (caar slab) id) (cons (cons id rec) (cdr slab)))
    (t (cons (car slab) (slab-put id rec (cdr slab))))))

(local
 (defthm sink-slab-p-of-slab-put
   (implies (and (posp id) (html-sink-rec-p rec) (sink-slab-p slab))
            (sink-slab-p (slab-put id rec slab)))))

(defun slab-remove (id slab)
  (declare (xargs :guard (and (posp id) (sink-slab-p slab)) :verify-guards t))
  (cond
    ((atom slab) nil)
    ((equal (caar slab) id) (slab-remove id (cdr slab)))
    (t (cons (car slab) (slab-remove id (cdr slab))))))

(local
 (defthm sink-slab-p-of-slab-remove
   (implies (and (posp id) (sink-slab-p slab))
            (sink-slab-p (slab-remove id slab)))))

(defun html-sink-write-bytes (id add-bytes open-tag-p slab)
  "Write `add-bytes` into `id` respecting `max_bytes` cap (atomic rollback on overflow)."
  (declare (xargs :guard (and (posp id) (natp add-bytes) (booleanp open-tag-p) (sink-slab-p slab))
                  :verify-guards t))
  (let ((rec (slab-get id slab)))
    (if (null rec)
        (list :not-found slab)
      (let ((next-len (+ (sink-byte-len rec) add-bytes)))
        (if (> next-len (sink-max-bytes rec))
            (list :memory-underbudget slab)
          (list :ok (slab-put id
                              (make-html-sink-rec next-len open-tag-p (sink-max-bytes rec))
                              slab)))))))

(defun html-sink-checkpoint-step (id slab)
  "Flush pending tag and return `(list status checkpoint-offset next-slab)`."
  (declare (xargs :guard (and (posp id) (sink-slab-p slab)) :verify-guards t))
  (let ((rec (slab-get id slab)))
    (if (null rec)
        (list :not-found 0 slab)
      (let ((flushed (make-html-sink-rec (sink-byte-len rec) nil (sink-max-bytes rec))))
        (list :ok (sink-byte-len rec) (slab-put id flushed slab))))))

(defun html-sink-rollback-step (id cp slab)
  "Roll back `id` to exact byte offset `cp` and clear any pending open tag."
  (declare (xargs :guard (and (posp id) (natp cp) (sink-slab-p slab)) :verify-guards t))
  (let ((rec (slab-get id slab)))
    (cond
      ((null rec)                (list :not-found slab))
      ((> cp (sink-byte-len rec)) (list :invalid-arg slab))
      (t (list :ok (slab-put id
                             (make-html-sink-rec cp nil (sink-max-bytes rec))
                             slab))))))

(defun html-sink-finish-step (id out-cap slab)
  "Non-destructive two-phase finish matching `html.rs::sink_finish`:
retains `id` in `slab` on `out-cap < byte-len`, consumes `id` iff `out-cap >= byte-len`."
  (declare (xargs :guard (and (posp id) (natp out-cap) (sink-slab-p slab)) :verify-guards t))
  (let ((rec (slab-get id slab)))
    (if (null rec)
        (list :not-found 0 slab)
      (let ((need (sink-byte-len rec)))
        (if (< out-cap need)
            (list :memory-underbudget need slab)
          (list :ok need (slab-remove id slab)))))))

(defun html-sink-release-step (id slab)
  "Unconditional release of `id`; returns `:not-found` if already released or consumed."
  (declare (xargs :guard (and (posp id) (sink-slab-p slab)) :verify-guards t))
  (if (slab-get id slab)
      (list :ok (slab-remove id slab))
    (list :not-found slab)))
