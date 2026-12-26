;;;; cl/formal/models/traversal-proofs.lisp
;;;;
;;;; Domain 6 Inductive Proofs over `cl/mer/traversal.lisp`:
;;;; - Finite acyclic resource-tree `lineage`, `find-root`, and `inside?` invariants
;;;; - Explicit `@@viewname` prefix stops traversal immediately with 0 child lookups
;;;; - Exact path-segment partition conservation (zero dropped/duplicated segments)
;;;; - Virtual-root (`X-Vhm-Root`) prefix stripping soundness
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "std/lists/top" :dir :system)

;;; Finite Acyclic Resource-Tree Model ----------------------------------------
;;; A tree is modeled by a parent alist `parents` mapping `node -> (cons node parent-or-nil)`
;;; together with an explicit structural fuel `fuel` bounding tree depth.

(defun node-parent (node parents)
  (declare (xargs :guard (alistp parents)))
  (let ((cell (assoc-equal node parents)))
    (if cell (cdr cell) nil)))

(defun lineage-fuel (node parents fuel)
  "Model of `mer:lineage`: returns child-to-root node list `(node parent ... root)`."
  (declare (xargs :guard (and (alistp parents) (natp fuel))
                  :measure (nfix fuel)))
  (if (zp fuel)
      (list node)
    (let ((par (node-parent node parents)))
      (if (null par)
          (list node)
        (cons node (lineage-fuel par parents (- fuel 1)))))))

(defun find-root-fuel (node parents fuel)
  "Model of `mer:find-root`: walks parent links to root."
  (declare (xargs :guard (and (alistp parents) (natp fuel))
                  :measure (nfix fuel)))
  (if (zp fuel)
      node
    (let ((par (node-parent node parents)))
      (if (null par)
          node
        (find-root-fuel par parents (- fuel 1))))))

(defun inside-fuel-p (candidate ancestor parents fuel)
  "Model of `mer:inside?`: true iff ANCESTOR appears in CANDIDATE's lineage."
  (declare (xargs :guard (and (alistp parents) (natp fuel))))
  (if (member-equal ancestor (lineage-fuel candidate parents fuel)) t nil))

(local
 (defthm consp-of-lineage-fuel
   (consp (lineage-fuel node parents fuel))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm car-last-of-cons-consp
   (implies (consp xs)
            (equal (car (last (cons a xs)))
                   (car (last xs))))))

;; Theorem 1: On any finite acyclic resource tree, `(car (lineage n)) = n`,
;; `(car (last (lineage n))) = (find-root n)`, and `(inside? n (find-root n)) = t`.
(defthm lineage-root-and-head-invariants
  (and (equal (car (lineage-fuel node parents fuel)) node)
       (equal (car (last (lineage-fuel node parents fuel)))
              (find-root-fuel node parents fuel))
       (equal (inside-fuel-p node (find-root-fuel node parents fuel) parents fuel) t)))

;;; Explicit `@@viewname` & Resource-Tree Traversal Model ---------------------

(defun explicit-view-prefix-p (seg)
  "Exact model of `%mer-strip-explicit-view-prefix` in `cl/mer/traversal.lisp`."
  (declare (xargs :guard t))
  (and (stringp seg)
       (>= (length seg) 2)
       (equal (char seg 0) #\@)
       (equal (char seg 1) #\@)))

(defun strip-explicit-view-prefix (seg)
  (declare (xargs :guard (and (stringp seg) (explicit-view-prefix-p seg))))
  (subseq seg 2 (length seg)))

(defun lookup-child (cur seg children-alist)
  "Lookup `(cons cur seg)` in finite child transition table."
  (declare (xargs :guard (alistp children-alist)))
  (let ((cell (assoc-equal (cons cur seg) children-alist)))
    (if cell (cdr cell) nil)))

(defun traverse-steps-model (cur traversed-rev remaining children-alist)
  "Exact model of `%traverse-steps` in `cl/mer/traversal.lisp`.
Returns `(list ctx traversed subpath view-kind view-name child-lookups-list)`
where `view-kind` is `:none` | `:explicit` | `:implicit`."
  (declare (xargs :guard (and (string-listp traversed-rev)
                              (string-listp remaining)
                              (alistp children-alist))
                  :measure (len remaining)))
  (if (atom remaining)
      (list cur (acl2::rev traversed-rev) nil :none "" nil)
    (let ((seg (car remaining))
          (rest (cdr remaining)))
      (if (explicit-view-prefix-p seg)
          (list cur
                (acl2::rev traversed-rev)
                rest
                :explicit
                (strip-explicit-view-prefix seg)
                nil)
        (let ((child (lookup-child cur seg children-alist)))
          (if child
              (let ((sub (traverse-steps-model child
                                               (cons seg traversed-rev)
                                               rest
                                               children-alist)))
                (list (nth 0 sub)
                      (nth 1 sub)
                      (nth 2 sub)
                      (nth 3 sub)
                      (nth 4 sub)
                      (cons seg (nth 5 sub))))
            (list cur
                  (acl2::rev traversed-rev)
                  rest
                  :implicit
                  seg
                  (list seg))))))))

(defun reconstruct-traversal-segments (outcome)
  "Reconstruct the original input segment list from a `traverse-steps-model` outcome."
  (declare (xargs :guard (and (true-listp outcome)
                              (equal (len outcome) 6)
                              (true-listp (nth 1 outcome))
                              (stringp (nth 4 outcome)))))
  (let ((traversed (nth 1 outcome))
        (subpath   (nth 2 outcome))
        (vkind     (nth 3 outcome))
        (vname     (nth 4 outcome)))
    (append traversed
            (cond ((eq vkind :explicit)
                   (list (concatenate 'string "@@" vname)))
                  ((eq vkind :implicit)
                   (list vname))
                  (t nil))
            subpath)))

;; Theorem 2: When segment begins with `@@`, traversal stops IMMEDIATELY with
;; 0 child-resource lookups on `seg` or `rest`, exact `view-name`, `traversed`, and `subpath`.
(defthm explicit-view-prefix-stops-traversal
  (implies (explicit-view-prefix-p seg)
           (let ((out (traverse-steps-model cur traversed-rev (cons seg rest) children-alist)))
             (and (equal (nth 0 out) cur)
                  (equal (nth 1 out) (acl2::rev traversed-rev))
                  (equal (nth 2 out) rest)
                  (equal (nth 3 out) :explicit)
                  (equal (nth 4 out) (strip-explicit-view-prefix seg))
                  (null (nth 5 out))))))

;; Helper: concatenating `"@@"` and `(subseq seg 2 (length seg))` recovers `seg`
(local
 (defthm character-listp-of-cdr
   (implies (character-listp xs)
            (character-listp (cdr xs)))))

(local
 (defthm consp-cdr-when-len-ge-2
   (implies (<= 2 (len xs))
            (and (consp xs) (consp (cdr xs))))))

(local
 (defthm list-at-at-eq
   (implies (and (consp xs)
                 (consp (cdr xs))
                 (equal (car xs) #\@)
                 (equal (cadr xs) #\@))
            (equal (list* #\@ #\@ (cddr xs)) xs))))

(local
 (defthm concat-at-at-strip-recovers-seg
   (implies (explicit-view-prefix-p seg)
            (equal (concatenate 'string "@@" (strip-explicit-view-prefix seg))
                   seg))
   :hints (("Goal" :use ((:instance acl2::coerce-inverse-1 (x (cddr (coerce seg 'list))))
                         (:instance acl2::coerce-inverse-2 (x seg))
                         (:instance consp-cdr-when-len-ge-2 (xs (coerce seg 'list)))
                         (:instance list-at-at-eq (xs (coerce seg 'list))))
                   :in-theory (enable explicit-view-prefix-p
                                      strip-explicit-view-prefix)))))

(local
 (defthm segment-partition-conservation-general
   (implies (and (true-listp traversed-rev)
                 (string-listp remaining))
            (equal (reconstruct-traversal-segments
                    (traverse-steps-model cur traversed-rev remaining children-alist))
                   (append (acl2::rev traversed-rev) remaining)))
   :hints (("Goal" :induct (traverse-steps-model cur traversed-rev remaining children-alist)))))

;; Theorem 3: For EVERY traversal outcome, reconstructing `(traversed + view-seg + subpath)`
;; recovers the exact input segment list (zero dropped or duplicated path segments).
(defthm segment-partition-conservation
  (implies (string-listp segs)
           (equal (reconstruct-traversal-segments
                   (traverse-steps-model root nil segs children-alist))
                  segs))
  :hints (("Goal" :use ((:instance segment-partition-conservation-general
                                   (cur root) (traversed-rev nil) (remaining segs)))
                  :in-theory (disable segment-partition-conservation-general))))

;;; Virtual Root (`X-Vhm-Root`) Prefix Stripping Soundness --------------------

(defun list-prefix-p (pref full)
  (declare (xargs :guard (and (true-listp pref) (true-listp full))
                  :measure (len pref)))
  (if (atom pref)
      t
    (and (consp full)
         (equal (car pref) (car full))
         (list-prefix-p (cdr pref) (cdr full)))))

(defun strip-virtual-root-prefix (vhm-segs path-segs)
  "Strip leading VHM-SEGS from PATH-SEGS iff VHM-SEGS is an exact leading prefix."
  (declare (xargs :guard (and (string-listp vhm-segs) (string-listp path-segs))
                  :measure (len vhm-segs)))
  (if (atom vhm-segs)
      (cons t path-segs)
    (if (and (consp path-segs)
             (equal (car vhm-segs) (car path-segs)))
        (strip-virtual-root-prefix (cdr vhm-segs) (cdr path-segs))
      (cons nil path-segs))))

;; Theorem 4: `virtual-root` prefix stripping succeeds iff `vhm-segs` is an exact
;; leading prefix of `path-segs`, and `(append vhm-segs remainder) = path-segs`.
(defthm virtual-root-prefix-soundness
  (implies (and (true-listp vhm-segs)
                (true-listp path-segs))
           (let ((res (strip-virtual-root-prefix vhm-segs path-segs)))
             (and (iff (car res) (list-prefix-p vhm-segs path-segs))
                  (implies (list-prefix-p vhm-segs path-segs)
                           (equal (append vhm-segs (cdr res)) path-segs))
                  (equal (strip-virtual-root-prefix vhm-segs (append vhm-segs rel-segs))
                         (cons t rel-segs))))))
