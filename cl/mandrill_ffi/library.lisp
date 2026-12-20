;;;; Foreign shared library lifecycle, path resolution, `save-lisp-and-die` hooks,
;;;; and thread-safe reusable foreign scratch buffer utilities.
;;;;
;;;; ZERO `cffi:defcallback` registrations exist anywhere in `mandrill-ffi` — Tokio and
;;;; Rayon threads never invoke SBCL callbacks.

(in-package #:mandrill-ffi)

(defvar *workspace-root-pathname*
  (let* ((this-file (or *compile-file-truename* *load-truename*))
         (ffi-dir   (when this-file (make-pathname :name nil :type nil :defaults this-file)))
         (cl-dir    (when ffi-dir (ignore-errors (truename (merge-pathnames #P"../" ffi-dir))))))
    (when cl-dir (ignore-errors (truename (merge-pathnames #P"../" cl-dir)))))
  "Compile/load-time resolved repository root directory containing `dist/lib/`.")

(defvar *post-runtime-open-hook* nil
  "Zero-arg callback invoked by `reopen-runtime-library` after loading `libmandrill-runtime`.")

(defvar *foreign-scratch-pool* nil
  "Pool of reusable `(cons foreign-ptr capacity)` non-moving C byte buffers.")

#+sbcl
(defvar *foreign-scratch-lock*
  (sb-thread:make-mutex :name "mandrill-ffi-scratch-pool"))

(defun shared-library-extension ()
  #+darwin "dylib"
  #+(and unix (not darwin)) "so"
  #+win32 "dll"
  #-(or darwin unix win32) "so")

(defun shared-library-filename (stem)
  (format nil "~A.~A" stem (shared-library-extension)))

(defun getenv-string (name)
  (let ((val #+sbcl (sb-ext:posix-getenv name)
             #-sbcl (uiop:getenv name)))
    (when (and val (plusp (length val))) val)))

(defun executable-directory ()
  (let ((exe #+sbcl (or sb-ext:*runtime-pathname*
                        (when (and (boundp 'sb-ext:*posix-argv*) (first sb-ext:*posix-argv*))
                          (probe-file (first sb-ext:*posix-argv*))))
             #-sbcl nil))
    (when exe
      (make-pathname :name nil :type nil :defaults (or (probe-file exe) exe)))))

(defun find-ancestor-lib-dir (start-dir subdir filename)
  (when start-dir
    (loop with dir = (make-pathname :name nil :type nil :defaults start-dir)
          for hit = (probe-file (merge-pathnames (merge-pathnames filename subdir) dir))
          when hit return (make-pathname :name nil :type nil :defaults hit)
          do (let ((parent (ignore-errors (truename (merge-pathnames #P"../" dir)))))
               (when (or (null parent) (equal parent dir)) (return nil))
               (setf dir parent)))))

(defun resolve-library-override (env-var)
  (let ((raw (getenv-string env-var)))
    (when raw
      (or (probe-file raw)
          (error "Environment variable ~A points to nonexistent shared library: ~A" env-var raw)))))

(defun collect-library-search-dirs (stem)
  "Return candidate dirs containing STEM: `../lib/` (relative to exe), `dist/lib/`, `zig-out/lib/`."
  (let ((filename (shared-library-filename stem))
        (dirs nil))
    (flet ((add-dir (dir)
             (when dir
               (let ((hit (probe-file (merge-pathnames filename dir))))
                 (when hit
                   (pushnew (make-pathname :name nil :type nil :defaults hit) dirs :test #'equal))))))
      (let ((exe-dir (executable-directory)))
        (when exe-dir
          (add-dir (ignore-errors (truename (merge-pathnames #P"../lib/" exe-dir))))))
      (dolist (sub '(#P"dist/lib/" #P"zig-out/lib/"))
        (when *workspace-root-pathname*
          (add-dir (merge-pathnames sub *workspace-root-pathname*)))
        (add-dir (find-ancestor-lib-dir *default-pathname-defaults* sub filename))))
    (nreverse dirs)))

(cffi:define-foreign-library libmandrill-runtime
  (:darwin "libmandrill_runtime.dylib")
  (:unix "libmandrill_runtime.so")
  (t (:default "libmandrill_runtime")))

(cffi:define-foreign-library libmandrill-comptime
  (:darwin "libmandrill_comptime_v1.dylib")
  (:unix "libmandrill_comptime_v1.so")
  (t (:default "libmandrill_comptime_v1")))

(defun runtime-library-loaded-p ()  (cffi:foreign-library-loaded-p 'libmandrill-runtime))
(defun comptime-library-loaded-p () (cffi:foreign-library-loaded-p 'libmandrill-comptime))

(defun load-named-library (lib-symbol env-var stem)
  (unless (cffi:foreign-library-loaded-p lib-symbol)
    (let ((override (resolve-library-override env-var)))
      (cond
        (override
         (if (string= (file-namestring override) (shared-library-filename stem))
             (let ((cffi:*foreign-library-directories*
                     (list (make-pathname :name nil :type nil :defaults override))))
               (cffi:load-foreign-library lib-symbol))
             (progn
               (eval `(cffi:define-foreign-library ,lib-symbol (t ,(namestring override))))
               (cffi:load-foreign-library lib-symbol))))
        (t
         (let ((search-dirs (collect-library-search-dirs stem)))
           (if search-dirs
               (let ((cffi:*foreign-library-directories*
                       (append search-dirs cffi:*foreign-library-directories*)))
                 (cffi:load-foreign-library lib-symbol))
               (cffi:load-foreign-library lib-symbol)))))))
  lib-symbol)

(defun ensure-runtime-library-loaded ()
  (load-named-library 'libmandrill-runtime "MANDRILL_RUNTIME_LIB" "libmandrill_runtime"))

(defun ensure-comptime-library-loaded ()
  (load-named-library 'libmandrill-comptime "MANDRILL_COMPTIME_LIB" "libmandrill_comptime_v1"))

  ;; Reusable Foreign Scratch Buffers (Zero GC Pinning Hazards) ---------------

  (defmacro with-scratch-pool-lock (&body body)
    #+sbcl `(sb-thread:with-mutex (*foreign-scratch-lock*) ,@body)
    #-sbcl `(progn ,@body))

  (defun acquire-scratch-buffer (min-bytes)
    (declare (type (integer 1 *) min-bytes))
    (let ((entry (with-scratch-pool-lock (pop *foreign-scratch-pool*))))
      (cond
        ((null entry)
         (cons (cffi:foreign-alloc :uint8 :count min-bytes) min-bytes))
        ((>= (the (integer 0 *) (cdr entry)) min-bytes)
         entry)
        (t
         (cffi:foreign-free (car entry))
         (setf (car entry) (cffi:foreign-alloc :uint8 :count min-bytes)
               (cdr entry) min-bytes)
         entry))))

  (defun release-scratch-buffer (entry)
    (when entry
      (with-scratch-pool-lock (push entry *foreign-scratch-pool*)))
    (values))

  (defun release-all-scratch-buffers ()
    "Free every cached foreign scratch buffer back to C `free` before `save-lisp-and-die`."
    (let ((entries (with-scratch-pool-lock
                     (prog1 *foreign-scratch-pool*
                       (setf *foreign-scratch-pool* nil)))))
      (dolist (entry entries)
        (when (and (car entry) (not (cffi:null-pointer-p (car entry))))
          (cffi:foreign-free (car entry)))))
    (values))

  (defun copy-octets-to-foreign (octets ptr len)
    (declare (type fixnum len))
    (dotimes (i len)
      (setf (cffi:mem-aref ptr :uint8 i) (aref octets i)))
    (values))

  (defun call-with-octets-foreign-slice (octets fn)
    (declare (type function fn))
    (if (or (null octets) (zerop (length octets)))
        (funcall fn (cffi:null-pointer) 0)
        (let* ((len (length octets))
               (buf (acquire-scratch-buffer len)))
          (unwind-protect
               (progn
                 (copy-octets-to-foreign octets (car buf) len)
                 (funcall fn (car buf) len))
            (release-scratch-buffer buf)))))

  (defun call-with-utf8-foreign-slice (string fn)
    (declare (type function fn))
    (if (or (null string) (zerop (length string)))
        (funcall fn (cffi:null-pointer) 0)
        (call-with-octets-foreign-slice (babel:string-to-octets string :encoding :utf-8) fn)))

  (defun call-with-bytes-foreign-slice (data fn)
    (declare (type function fn))
    (cond
      ((null data)     (funcall fn (cffi:null-pointer) 0))
      ((stringp data)  (call-with-utf8-foreign-slice data fn))
      (t               (call-with-octets-foreign-slice data fn))))

  (defun call-with-foreign-out-buffer (capacity fn)
    (declare (type (integer 0 *) capacity) (type function fn))
    (if (zerop capacity)
        (funcall fn (cffi:null-pointer) 0)
        (let ((buf (acquire-scratch-buffer capacity)))
          (unwind-protect (funcall fn (car buf) capacity)
            (release-scratch-buffer buf)))))

  (defmacro with-utf8-foreign-slice ((ptr-var len-var string-form) &body body)
    `(call-with-utf8-foreign-slice ,string-form
       (lambda (,ptr-var ,len-var) (declare (ignorable ,ptr-var ,len-var)) ,@body)))

  (defmacro with-octets-foreign-slice ((ptr-var len-var octets-form) &body body)
    `(call-with-octets-foreign-slice ,octets-form
       (lambda (,ptr-var ,len-var) (declare (ignorable ,ptr-var ,len-var)) ,@body)))

  (defmacro with-bytes-foreign-slice ((ptr-var len-var data-form) &body body)
    `(call-with-bytes-foreign-slice ,data-form
       (lambda (,ptr-var ,len-var) (declare (ignorable ,ptr-var ,len-var)) ,@body)))

  (defmacro with-foreign-out-buffer ((ptr-var cap-var capacity-form) &body body)
    `(call-with-foreign-out-buffer ,capacity-form
       (lambda (,ptr-var ,cap-var) (declare (ignorable ,ptr-var ,cap-var)) ,@body)))

  (defun read-foreign-utf8-string (ptr len)
    (if (or (zerop len) (cffi:null-pointer-p ptr))
        ""
        (cffi:foreign-string-to-lisp ptr :count len :encoding :utf-8)))

  (defun read-foreign-octets (ptr len)
    (let ((out (make-array len :element-type '(unsigned-byte 8))))
      (unless (or (zerop len) (cffi:null-pointer-p ptr))
        (dotimes (i len)
          (setf (aref out i) (cffi:mem-aref ptr :uint8 i))))
      out))

  (defun %read-u32-le-checked (octets pos total)
    (when (> (+ pos 4) total)
      (error "Truncated packed header buffer: expected 4-byte u32_le at offset ~D (length ~D)"
             pos total))
    (logior (aref octets pos)
            (ash (aref octets (+ pos 1)) 8)
            (ash (aref octets (+ pos 2)) 16)
            (ash (aref octets (+ pos 3)) 24)))

  (defun unpack-header-pairs (octets)
    "Decode Rust's binary-packed header format `[count:u32_le]([klen:u32_le][k_utf8][vlen:u32_le][v_utf8])...`
into an alist `((k . v) ...)`."
    (when (or (null octets) (zerop (length octets)))
      (return-from unpack-header-pairs nil))
    (let* ((total (length octets))
           (pos 0)
           (count (%read-u32-le-checked octets pos total)))
      (incf pos 4)
      (labels ((take-str ()
                 (let ((len (%read-u32-le-checked octets pos total)))
                   (incf pos 4)
                   (when (> (+ pos len) total)
                     (error "Truncated packed header string: need ~D bytes at offset ~D (length ~D)"
                            len pos total))
                   (prog1 (babel:octets-to-string octets :start pos :end (+ pos len) :encoding :utf-8)
                     (incf pos len)))))
        (loop repeat count
              collect (cons (take-str) (take-str))))))

  ;; CFFI Marshalling Helpers -------------------------------------------------

  (defmacro def-rt-cfun (c-name lisp-name (&rest args))
    "Define a `libmandrill-runtime` C-ABI binding returning `MandrillStatus` (`:int32`)."
    `(cffi:defcfun (,c-name ,lisp-name :library libmandrill-runtime) :int32 ,@args))

  (defmacro with-foreign-slices (bindings &body body)
    "Sequentially bind foreign slices (`(ptr len form &optional kind)` with kind `:utf8`/`:octets`/`:bytes`)."
    (if (null bindings)
        `(progn ,@body)
        (destructuring-bind (ptr-var len-var form &optional (kind :utf8)) (first bindings)
          (let ((wrapper (ecase kind
                           (:utf8   'with-utf8-foreign-slice)
                           (:octets 'with-octets-foreign-slice)
                           (:bytes  'with-bytes-foreign-slice))))
            `(,wrapper (,ptr-var ,len-var ,form)
               (with-foreign-slices ,(rest bindings) ,@body))))))

  (defmacro set-foreign-slots! (ptr struct-type &rest slot-values)
    "Populate scalar `(slot val)` and `(:slice slot ptr len)` fields on STRUCT-TYPE at PTR."
    (let ((p (gensym "PTR")))
      `(let ((,p ,ptr))
         ,@(loop for entry in slot-values
                 collect (if (eq (first entry) :slice)
                             (destructuring-bind (tag slot dptr dlen) entry
                               (declare (ignore tag))
                               `(write-borrowed-slice!
                                 (cffi:foreign-slot-pointer ,p '(:struct ,struct-type) ',slot)
                                 ,dptr ,dlen))
                             (destructuring-bind (slot val) entry
                               `(setf (cffi:foreign-slot-value ,p '(:struct ,struct-type) ',slot) ,val))))
         ,p)))

  (defmacro with-out-scalar ((var cffi-type &key (initial 0) (always-return nil)) &body status-forms)
    (let ((st (gensym "STATUS")))
      `(cffi:with-foreign-object (,var ,cffi-type)
         (setf (cffi:mem-ref ,var ,cffi-type) ,initial)
         (let ((,st (progn ,@status-forms)))
           ,(if always-return
                `(values ,st (cffi:mem-ref ,var ,cffi-type))
                `(if (= ,st +mandrill-status-ok+)
                     (values ,st (cffi:mem-ref ,var ,cffi-type))
                     (values ,st nil)))))))

  ;; Clean `save-lisp-and-die` Close / Reopen Lifecycle -----------------------

  (defun close-for-image-dump ()
    "Release all scratch buffers and close BOTH `libmandrill-comptime` and `libmandrill-runtime`."
    (release-all-scratch-buffers)
    (when (comptime-library-loaded-p) (cffi:close-foreign-library 'libmandrill-comptime))
    (when (runtime-library-loaded-p)  (cffi:close-foreign-library 'libmandrill-runtime))
    t)

  (defun reopen-runtime-library ()
    "Reopen ONLY `libmandrill-runtime` at binary startup and re-run `verify-runtime-abi!`."
    (ensure-runtime-library-loaded)
    (when *post-runtime-open-hook* (funcall *post-runtime-open-hook*))
    t)

(eval-when (:load-toplevel :execute)
  (ensure-runtime-library-loaded))
