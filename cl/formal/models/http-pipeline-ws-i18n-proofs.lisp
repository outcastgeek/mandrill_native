;;;; cl/formal/models/http-pipeline-ws-i18n-proofs.lisp
;;;;
;;;; Domain 12 Inductive Proofs over Cross-FFI HTTP Pipeline Ordering, BodyLimit (`413`),
;;;; WebSocket RFC 6455 Linearity & Payload Release, and RFC 4647 Locale Fallback /
;;;; Pinned i18n Generation Consistency (`http.rs` + `web.rs`):
;;;; - Non-WS request exceeding `effective_max_body_bytes` ALWAYS returns 413 with 0 CL dispatch
;;;; - `After` pipeline stages run strictly after `WebRequestHooks` defaults, overriding targeted
;;;;   headers while preserving every non-overridden default header (`CSP`, `X-Content-Type-Options`)
;;;; - RFC 6455 Ping/Pong payloads > 125 bytes ALWAYS fail `:invalid-arg`
;;;; - WebSocket `Close` removes `conn_id` linearly (subsequent sends -> `:not-found`, siblings intact)
;;;; - Pinned payload on failed `EventRing::push_async` is released immediately (0 leaks)
;;;; - RFC 4647 locale fallback resolves exact -> parent -> default, and pinned generation
;;;;   lookups are invariant across concurrent new catalog publications
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

;;; 1. HTTP `BodyLimit` (`413 Payload Too Large`) Model (`http.rs`) -----------

(defun effective-max-body-bytes (configured default-cap)
  (declare (xargs :guard (and (natp configured) (posp default-cap))))
  (if (> configured 0) configured default-cap))

(defun http-body-gate-step (is-ws-p body-len configured-cap default-cap)
  "Model of `SharedServerCore::dispatch_cl_request` body-size check.
Returns `(list status cl-events-pushed active-reqs-allocated)`."
  (declare (xargs :guard (and (booleanp is-ws-p)
                              (natp body-len)
                              (natp configured-cap)
                              (posp default-cap))))
  (if is-ws-p
      (list :dispatch-ws 1 1)
    (let ((limit (effective-max-body-bytes configured-cap default-cap)))
      (if (> body-len limit)
          (list 413 0 0)
        (list :dispatch-http 1 1)))))

;;; 2. Response Header Pipeline Ordering (`BrowserDefaults` -> `After` stages)

(defun hdr-alist-p (xs)
  (declare (xargs :guard t))
  (if (atom xs)
      (null xs)
    (and (consp (car xs))
         (stringp (caar xs))
         (stringp (cdar xs))
         (hdr-alist-p (cdr xs)))))

(defun hdr-get (name hdrs)
  (declare (xargs :guard (and (stringp name) (hdr-alist-p hdrs))))
  (cond
    ((atom hdrs) nil)
    ((equal (caar hdrs) name) (cdar hdrs))
    (t (hdr-get name (cdr hdrs)))))

(defun hdr-set (name val hdrs)
  (declare (xargs :guard (and (stringp name) (stringp val) (hdr-alist-p hdrs))))
  (cond
    ((atom hdrs) (list (cons name val)))
    ((equal (caar hdrs) name) (cons (cons name val) (cdr hdrs)))
    (t (cons (car hdrs) (hdr-set name val (cdr hdrs))))))

(local
 (defthm hdr-alist-p-of-hdr-set
   (implies (and (stringp name) (stringp val) (hdr-alist-p hdrs))
            (hdr-alist-p (hdr-set name val hdrs)))))

(local
 (defthm hdr-get-of-hdr-set-same
   (implies (and (stringp name) (stringp val) (hdr-alist-p hdrs))
            (equal (hdr-get name (hdr-set name val hdrs)) val))))

(local
 (defthm hdr-get-of-hdr-set-other
   (implies (and (stringp name) (stringp other) (not (equal name other)))
            (equal (hdr-get other (hdr-set name val hdrs))
                   (hdr-get other hdrs)))))

(defun hdr-apply-list (updates hdrs)
  (declare (xargs :guard (and (hdr-alist-p updates) (hdr-alist-p hdrs))))
  (if (atom updates)
      hdrs
    (hdr-apply-list (cdr updates)
                    (hdr-set (caar updates) (cdar updates) hdrs))))

(local
 (defthm hdr-alist-p-of-hdr-apply-list
   (implies (and (hdr-alist-p updates) (hdr-alist-p hdrs))
            (hdr-alist-p (hdr-apply-list updates hdrs)))))

(defun hdr-has-key-p (name updates)
  (declare (xargs :guard (and (stringp name) (hdr-alist-p updates))))
  (cond
    ((atom updates) nil)
    ((equal (caar updates) name) t)
    (t (hdr-has-key-p name (cdr updates)))))

(local
 (defthm hdr-get-preserved-when-not-in-updates
   (implies (and (stringp name)
                 (hdr-alist-p updates)
                 (hdr-alist-p hdrs)
                 (not (hdr-has-key-p name updates)))
            (equal (hdr-get name (hdr-apply-list updates hdrs))
                   (hdr-get name hdrs)))))

(defun apply-after-stages-model (resp-hdrs browser-defaults after-stages)
  "Model of `SharedServerCore::apply_after_stages`:
applies `WebRequestHooks::apply_response_headers` FIRST, then app `After` stages."
  (declare (xargs :guard (and (hdr-alist-p resp-hdrs)
                              (hdr-alist-p browser-defaults)
                              (hdr-alist-p after-stages))))
  (hdr-apply-list after-stages (hdr-apply-list browser-defaults resp-hdrs)))

;;; 3. WebSocket RFC 6455 Control-Frame, Close Linearity & Pin-Push Safety ----

(defun ws-conn-list-p (xs)
  (declare (xargs :guard t))
  (if (atom xs)
      (null xs)
    (and (posp (car xs)) (ws-conn-list-p (cdr xs)))))

(defun ws-remove-conn (cid conns)
  (declare (xargs :guard (and (posp cid) (ws-conn-list-p conns))))
  (cond
    ((atom conns) nil)
    ((equal (car conns) cid) (ws-remove-conn cid (cdr conns)))
    (t (cons (car conns) (ws-remove-conn cid (cdr conns))))))

(local
 (defthm ws-conn-list-p-of-remove
   (implies (and (posp cid) (ws-conn-list-p conns))
            (ws-conn-list-p (ws-remove-conn cid conns)))))

(local
 (defthm member-of-ws-remove-conn
   (iff (member-equal x (ws-remove-conn cid conns))
        (and (not (equal x cid)) (member-equal x conns)))))

(defun ws-send-step (conns cid frame-kind payload-len)
  "Model of `ServerState::ws_send` / `ws_send_ping` / `ws_send_pong` / `ws_close`.
Returns `(list status next-conns)`."
  (declare (xargs :guard (and (ws-conn-list-p conns)
                              (posp cid)
                              (natp payload-len))))
  (cond
    ((and (or (eq frame-kind :ping) (eq frame-kind :pong))
          (> payload-len 125))
     (list :invalid-arg conns))
    ((not (member-equal cid conns))
     (list :not-found conns))
    ((eq frame-kind :close)
     (list :ok (ws-remove-conn cid conns)))
    (t
     (list :ok conns))))

(defun pin-and-push-payload-step (pinned-count pin-ok-p push-ok-p)
  "Model of `emit_ws_payload` / `tokio_ops` / `rayon_ops` / `cms`:
pins payload; if `push_async` fails, releases immediately so 0 payloads leak!"
  (declare (xargs :guard (and (natp pinned-count) (booleanp pin-ok-p) (booleanp push-ok-p))))
  (if (not pin-ok-p)
      pinned-count
    (let ((after-pin (+ 1 pinned-count)))
      (if push-ok-p
          after-pin
        (- after-pin 1)))))

;;; 4. RFC 4647 Locale Fallback & Pinned Generation Consistency (`web.rs`) ----

(defun catalog-map-p (m)
  "Alist mapping `(locale . key) -> translation-string`."
  (declare (xargs :guard t))
  (if (atom m)
      (null m)
    (and (consp (car m))
         (consp (caar m))
         (stringp (caaar m))
         (stringp (cdaar m))
         (stringp (cdar m))
         (catalog-map-p (cdr m)))))

(defun cat-lookup (loc key cat)
  (declare (xargs :guard (and (stringp loc) (stringp key) (catalog-map-p cat))))
  (cond
    ((atom cat) nil)
    ((and (equal (caaar cat) loc)
          (equal (cdaar cat) key))
     (cdar cat))
    (t (cat-lookup loc key (cdr cat)))))

(defun resolve-locale-chain (req-loc parent-loc default-loc key cat)
  "Exact model of RFC 4647 fallback in `web.rs::resolve_catalog_entry`:
1. Exact match `(req-loc, key)`
2. Parent subtag `(parent-loc, key)` (when `parent-loc` non-empty)
3. Default locale `(default-loc, key)`"
  (declare (xargs :guard (and (stringp req-loc) (stringp parent-loc)
                              (stringp default-loc) (stringp key)
                              (catalog-map-p cat))))
  (let ((v1 (cat-lookup req-loc key cat)))
    (if v1
        (cons req-loc v1)
      (let ((v2 (if (> (length parent-loc) 0) (cat-lookup parent-loc key cat) nil)))
        (if v2
            (cons parent-loc v2)
          (let ((v3 (cat-lookup default-loc key cat)))
            (if v3 (cons default-loc v3) nil)))))))

(defun gen-table-p (gens)
  "Immutable generation table mapping `gen-id -> catalog-map`."
  (declare (xargs :guard t))
  (if (atom gens)
      (null gens)
    (and (consp (car gens))
         (posp (caar gens))
         (catalog-map-p (cdar gens))
         (gen-table-p (cdr gens)))))

(defun gen-lookup (gid gens)
  (declare (xargs :guard (and (posp gid) (gen-table-p gens))))
  (cond
    ((atom gens) nil)
    ((equal (caar gens) gid) (cdar gens))
    (t (gen-lookup gid (cdr gens)))))

(defun gen-publish (new-gid new-cat gens)
  "Publishing a strictly fresh generation `new-gid` appends without mutating older generations."
  (declare (xargs :guard (and (posp new-gid) (catalog-map-p new-cat) (gen-table-p gens))))
  (cons (cons new-gid new-cat) gens))

;;; ===========================================================================
;;; Mandatory Domain 12 Theorems 1–6
;;; ===========================================================================

;; Theorem 1: Non-WS request exceeding effective `max_body_bytes` ALWAYS returns 413
;; with 0 CL `EventRing` pushes and 0 `ActiveHttpRequest` allocations.
(defthm http-body-limit-fail-closed-413-zero-cl-dispatch
  (implies (and (natp body-len)
                (natp configured-cap)
                (posp default-cap)
                (> body-len (effective-max-body-bytes configured-cap default-cap)))
           (equal (http-body-gate-step nil body-len configured-cap default-cap)
                  (list 413 0 0))))

;; Theorem 2: `After` stages override `BrowserDefaults` cleanly while preserving
;; every non-overridden framework security header (e.g. `Content-Security-Policy`).
(defthm after-stage-overrides-browser-defaults-preserving-siblings
  (implies (and (hdr-alist-p resp-hdrs)
                (hdr-alist-p browser-defaults)
                (stringp target-hdr)
                (stringp override-val)
                (stringp sibling-hdr)
                (not (equal target-hdr sibling-hdr)))
           (let* ((after (list (cons target-hdr override-val)))
                  (out   (apply-after-stages-model resp-hdrs browser-defaults after)))
             (and (equal (hdr-get target-hdr out) override-val)
                  (equal (hdr-get sibling-hdr out)
                         (hdr-get sibling-hdr
                                  (hdr-apply-list browser-defaults resp-hdrs)))))))

;; Theorem 3: RFC 6455 Ping/Pong control frames > 125 bytes ALWAYS fail `:invalid-arg`
;; without altering active WebSocket connections.
(defthm ws-control-frame-over-125-bytes-rejected
  (implies (and (ws-conn-list-p conns)
                (posp cid)
                (natp payload-len)
                (> payload-len 125)
                (or (eq kind :ping) (eq kind :pong)))
           (equal (ws-send-step conns cid kind payload-len)
                  (list :invalid-arg conns))))

;; Theorem 4: WebSocket `Close` removes `cid` atomically so every subsequent send on
;; `cid` fails `:not-found` while sibling connections remain intact.
(defthm ws-close-linear-and-isolates-siblings
  (implies (and (ws-conn-list-p conns)
                (posp cid)
                (posp other-cid)
                (not (equal cid other-cid))
                (natp next-len)
                (<= next-len 125))
           (let* ((closed (ws-send-step conns cid :close 0))
                  (conns1 (nth 1 closed)))
             (and (equal (nth 0 (ws-send-step conns1 cid next-kind next-len))
                         :not-found)
                  (iff (member-equal other-cid conns1)
                       (member-equal other-cid conns))))))

;; Theorem 5: Pinning a payload and failing `EventRing::push_async` immediately releases
;; the pinned slot so `pinned-count` is conserved (0 leaks on shutdown!).
(defthm failed-event-ring-push-releases-pinned-payload-zero-leak
  (implies (and (natp pinned-count)
                (booleanp pin-ok-p))
           (equal (pin-and-push-payload-step pinned-count pin-ok-p nil)
                  pinned-count)))

;; Theorem 6A: RFC 4647 fallback precedence — exact match beats parent & default;
;; missing exact falls back to parent (`fr-CA` -> `fr`); missing both falls back to default.
(defthm rfc4647-locale-fallback-precedence
  (implies (and (stringp req-loc)
                (stringp parent-loc)
                (stringp default-loc)
                (stringp key)
                (catalog-map-p cat))
           (and
            (implies (cat-lookup req-loc key cat)
                     (equal (resolve-locale-chain req-loc parent-loc default-loc key cat)
                            (cons req-loc (cat-lookup req-loc key cat))))
            (implies (and (not (cat-lookup req-loc key cat))
                          (> (length parent-loc) 0)
                          (cat-lookup parent-loc key cat))
                     (equal (resolve-locale-chain req-loc parent-loc default-loc key cat)
                            (cons parent-loc (cat-lookup parent-loc key cat))))
            (implies (and (not (cat-lookup req-loc key cat))
                          (or (equal (length parent-loc) 0)
                              (not (cat-lookup parent-loc key cat)))
                          (cat-lookup default-loc key cat))
                     (equal (resolve-locale-chain req-loc parent-loc default-loc key cat)
                            (cons default-loc (cat-lookup default-loc key cat)))))))

;; Theorem 6B: Pinned i18n generation consistency — publishing a newer catalog generation
;; `new-gid != pinned-gid` NEVER mutates translations for requests pinned to `pinned-gid`.
(defthm pinned-i18n-generation-invariant-under-reload
  (implies (and (posp pinned-gid)
                (posp new-gid)
                (not (equal pinned-gid new-gid))
                (catalog-map-p new-cat)
                (gen-table-p gens))
           (equal (gen-lookup pinned-gid (gen-publish new-gid new-cat gens))
                  (gen-lookup pinned-gid gens))))
