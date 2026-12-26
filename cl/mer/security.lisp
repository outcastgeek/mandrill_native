;;;; cl/mer/security.lisp
;;;;
;;;; Pyramid 2.0 Security (`ISecurityPolicy`, `ACLHelper` + full `__parent__` lineage,
;;;; `principals-allowed-by-permission`, `has-permission`, method+URI-bound
;;;; `ProtectedRequestGrant` CSRF across header/query/form-body, `first-set-cookie-pair`
;;;; via Rust `cookie::Cookie::parse`, and `protected-mutating-view` Negative Proof #15)
;;;; standing strictly on `cl/effect_server_identity` -> `identity_rs`.

(cl:in-package #:mer)

(coalton-toplevel

  ;; Identity Error Mapping, Credential Lookup, & Cookie Pair Extraction -------

  (define (%identity-error->mer-error err)
    (status-code->mer-error (id:identity-error->status err) (id:identity-error-message err)))

  (define (%request-auth-credential req)
    (match (req-header req "cookie")
      ((Some c) (if (eff:str-empty? c) (req-header req "authorization") (Some c)))
      ((None)   (req-header req "authorization"))))

  (declare first-set-cookie-pair ((List srv:HeaderPair) -> String))
  (define (first-set-cookie-pair hdrs)
    "Extract `\"name=value\"` from the first `Set-Cookie` header in `hdrs` via Rust `cookie::Cookie::parse`."
    (match (eff:find-by (fn (h) (== (str:downcase (srv:header-pair-name h)) "set-cookie")) hdrs)
      ((None) "")
      ((Some hdr) (eff:result-or "" (srv:server-parse-set-cookie-pair (srv:header-pair-value hdr))))))

  ;; Anonymous Sentinel --------------------------------------------------------

  (declare no-permission-required String)
  (define no-permission-required "__mer_no_permission_required__")
  (declare permission-is-anonymous? (String -> Boolean))
  (define (permission-is-anonymous? perm) (== perm no-permission-required))

  ;; Pyramid Principals, ACL Actions, Permissions, & ACEs ----------------------

  (derive Eq)
  (define-type Principal
    Everyone
    Authenticated
    (PrincipalUser String)
    (PrincipalRole String)
    (PrincipalPermission String))

  (repr :enum)
  (derive Eq)
  (define-type AclAction Allow Deny)

  (derive Eq)
  (define-type AclPermission
    (Perm String)
    AllPermissions))

(eff:def-record AclAce (:prefix "ace" :eq cl:t :make make-ace)
  (:action     AclAction)
  (:principal  Principal)
  (:permission AclPermission))

(eff:def-record IdentitySecurityPolicy (:prefix "identity-policy")
  (:max-cookie-bytes :ufix)
  (:max-token-bytes  :ufix))

(eff:def-record CsrfOptions ()
  (:require      :bool   :accessor csrf-require?)
  (:check-origin :bool   :accessor csrf-check-origin?)
  (:header-name  :string :accessor csrf-header-name)
  (:param-name   :string :accessor csrf-param-name))

;;; Unified Compile-Time ACL Normalization & Compilation (`#:mer-internal`) ---

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun mi:%canonical-permission-name (v)
    "Normalize permission designator (converting keyword `:order/create` -> `\"order:create\"`)."
    (cl:if (cl:keywordp v)
           (cl:substitute #\: #\/ (cl:string-downcase (cl:symbol-name v)))
           v))

  (cl:defun %acl-norm-role-or-user (v)
    (cl:cond
      ((cl:keywordp v) (cl:string-downcase (cl:symbol-name v)))
      (cl:t            v)))

  (cl:defun mi:%compile-acl-principal (form)
    (cl:cond
      ((cl:eq form :everyone)      'Everyone)
      ((cl:eq form :authenticated) 'Authenticated)
      ((cl:and (cl:consp form) (cl:symbolp (cl:car form))
               (cl:string-equal (cl:symbol-name (cl:car form)) "ROLE"))
       `(PrincipalRole ,(%acl-norm-role-or-user (cl:second form))))
      ((cl:and (cl:consp form) (cl:symbolp (cl:car form))
               (cl:string-equal (cl:symbol-name (cl:car form)) "USER"))
       `(PrincipalUser ,(%acl-norm-role-or-user (cl:second form))))
      ((cl:and (cl:consp form) (cl:symbolp (cl:car form))
               (cl:string-equal (cl:symbol-name (cl:car form)) "PERM"))
       `(PrincipalPermission ,(mi:%canonical-permission-name (cl:second form))))
      (cl:t form)))

  (cl:defun mi:%compile-acl-perm (form)
    (cl:cond
      ((cl:or (cl:eq form :all) (cl:eq form 'AllPermissions)) 'AllPermissions)
      ((cl:and (cl:consp form) (cl:symbolp (cl:car form))
               (cl:string-equal (cl:symbol-name (cl:car form)) "PERM"))
       `(Perm ,(mi:%canonical-permission-name (cl:second form))))
      (cl:t `(Perm ,(mi:%canonical-permission-name form)))))

  (cl:defun %acl-entry-form-p (form)
    (cl:and (cl:consp form) (cl:symbolp (cl:car form))
            (cl:member (cl:symbol-name (cl:car form))
                       '("ALLOW" "DENY" "ALLOW-PERMS") :test #'cl:string-equal)))

  (cl:defun %acl-multi-perm-list-p (form)
    (cl:and (cl:consp form)
            (cl:not (cl:and (cl:symbolp (cl:car form))
                            (cl:string-equal (cl:symbol-name (cl:car form)) "PERM")))
            (cl:every (cl:lambda (x)
                        (cl:or (cl:keywordp x) (cl:stringp x) (cl:eq x 'AllPermissions)))
                      form)))

  (cl:defun mi:%compile-acl-entries (entries)
    "Expand a list of declarative ACL clauses (`:allow`, `:deny`, `:allow-perms`, multi-perm lists)
     into a flat list of `(mer:make-ace ...)` forms."
    (cl:let ((aces cl:nil))
      (cl:dolist (entry entries (cl:nreverse aces))
        (cl:unless (%acl-entry-form-p entry)
          (cl:error "ACL entry must be (:allow|:deny principal perm-or-perms) or (:allow-perms p1 ...), got ~S"
                    entry))
        (cl:let ((verb-name (cl:symbol-name (cl:car entry))))
          (cl:cond
            ((cl:string-equal verb-name "ALLOW-PERMS")
             (cl:let* ((raw-perms (cl:cdr entry))
                       (perms (cl:if (cl:and (cl:= (cl:length raw-perms) 1)
                                             (cl:consp (cl:first raw-perms))
                                             (%acl-multi-perm-list-p (cl:first raw-perms)))
                                     (cl:first raw-perms)
                                     raw-perms)))
               (cl:dolist (p perms)
                 (cl:let ((pn (mi:%canonical-permission-name p)))
                   (cl:push `(make-ace Allow (PrincipalPermission ,pn) (Perm ,pn)) aces)))))
            (cl:t
             (cl:unless (cl:= (cl:length entry) 3)
               (cl:error "ACL entry (:allow|:deny principal perm) expects 3 elements, got ~S" entry))
             (cl:let ((act (cl:if (cl:string-equal verb-name "ALLOW") 'Allow 'Deny))
                      (prin (mi:%compile-acl-principal (cl:second entry)))
                      (pm (cl:third entry)))
               (cl:if (%acl-multi-perm-list-p pm)
                      (cl:dolist (one-pm pm)
                        (cl:push `(make-ace ,act ,prin ,(mi:%compile-acl-perm one-pm)) aces))
                      (cl:push `(make-ace ,act ,prin ,(mi:%compile-acl-perm pm)) aces)))))))))

  (cl:defun %acl-entries->coalton-list (entries)
    (cl:let ((aces (mi:%compile-acl-entries entries)))
      (cl:if (cl:null aces)
             'coalton:Nil
             `(coalton:make-list ,@aces))))

  (cl:defun mi:%compile-acl-expr (form)
    (cl:cond
      ((cl:null form) 'coalton:Nil)
      ((%acl-entry-form-p form) (%acl-entries->coalton-list (cl:list form)))
      ((cl:and (cl:consp form) (cl:symbolp (cl:car form))
               (cl:string-equal (cl:symbol-name (cl:car form)) "IF"))
       `(coalton:if ,(cl:second form)
                    ,(mi:%compile-acl-expr (cl:third form))
                    ,(mi:%compile-acl-expr (cl:fourth form))))
      ((cl:and (cl:consp form) (cl:symbolp (cl:car form))
               (cl:string-equal (cl:symbol-name (cl:car form)) "LIST")
               (cl:every #'%acl-entry-form-p (cl:cdr form)))
       (%acl-entries->coalton-list (cl:cdr form)))
      ((cl:and (cl:consp form) (cl:every #'%acl-entry-form-p form))
       (%acl-entries->coalton-list form))
      (cl:t form))))

(cl:defmacro csrf-options (cl:&key ((:require req-opt) 'coalton:True)
                                   ((:check-origin check-opt) 'coalton:True)
                                   ((:header hdr-opt) "X-CSRF-Token")
                                   ((:param param-opt) "csrf_token"))
  "Data-driven Clojure/Malli builder for `CsrfOptions`:
     (csrf-options :require True :check-origin True :header \"X-CSRF-Token\" :param \"csrf_token\")"
  (cl:labels ((norm-bool (v)
                (cl:cond
                  ((cl:member v '(cl:t coalton:True :true) :test #'cl:eq) 'coalton:True)
                  ((cl:member v '(cl:nil coalton:Nil coalton:False :false) :test #'cl:eq) 'coalton:False)
                  (cl:t v))))
    `(%make-csrf-options ,(norm-bool req-opt) ,(norm-bool check-opt) ,hdr-opt ,param-opt)))

(cl:defmacro acl-list (cl:&body entries)
  "Data-driven Clojure/Malli builder for `(List AclAce)` supporting keyword roles/permissions,
   `(:allow-perms :a :b ...)`, and multi-permission lists `(:allow (:role :barista) (:order/view :order/advance))`:
     (mer:acl-list (:allow-perms :order/create :order/view)
                   (:allow (:role :barista) (:order/view :order/advance))
                   (:allow (:role :admin) :all)
                   (:deny  :everyone :order/advance))"
  (%acl-entries->coalton-list entries))

(coalton-toplevel

  ;; HasAcl Typeclass & AclDecision --------------------------------------------

  (define-class (HasAcl :res)
    (resource-acl (:res -> (List AclAce))))

  (define-instance (ResourceNode Unit)
    (define (resource-parent _) None)
    (define (resource-name _) ""))

  (define-instance (HasAcl Unit)
    (define (resource-acl _) Nil))

  (define-instance (ResourceNode (List AclAce))
    (define (resource-parent _) None)
    (define (resource-name _) ""))

  (define-instance (HasAcl (List AclAce))
    (define (resource-acl aces) aces))

  (define-instance (HasAcl BoxedResource)
    (define (resource-acl res)
      (let ((raw (boxed-resource-acl res))
            (empty-aces (the (List AclAce) Nil)))
        (lisp (-> (List AclAce)) (raw empty-aces)
          (cl:if (cl:listp raw) raw empty-aces)))))

  (repr :enum)
  (derive Eq)
  (define-type AclDecision AclAllowed AclDenied)

  (declare acl-allowed? (AclDecision -> Boolean))
  (define (acl-allowed? dec) (== dec AclAllowed))

  ;; Pyramid ACLHelper Evaluation (Backed by ACL2 Guard-Verified `acl-kernel`)

  (declare %principal->kernel (Principal -> eff:RawVal))
  (define (%principal->kernel p)
    (match p
      ((Everyone)              (lisp (-> eff:RawVal) () :everyone))
      ((Authenticated)         (lisp (-> eff:RawVal) () :authenticated))
      ((PrincipalUser s)       (lisp (-> eff:RawVal) (s) (cl:cons :user s)))
      ((PrincipalRole s)       (lisp (-> eff:RawVal) (s) (cl:cons :role s)))
      ((PrincipalPermission s) (lisp (-> eff:RawVal) (s) (cl:cons :perm s)))))

  (declare %kernel->principal (eff:RawVal -> Principal))
  (define (%kernel->principal k)
    (cond
      ((lisp (-> Boolean) (k) (cl:eq k :everyone))      Everyone)
      ((lisp (-> Boolean) (k) (cl:eq k :authenticated)) Authenticated)
      ((lisp (-> Boolean) (k) (cl:and (cl:consp k) (cl:eq (cl:car k) :user)))
       (PrincipalUser (lisp (-> String) (k) (cl:cdr k))))
      ((lisp (-> Boolean) (k) (cl:and (cl:consp k) (cl:eq (cl:car k) :role)))
       (PrincipalRole (lisp (-> String) (k) (cl:cdr k))))
      (True
       (PrincipalPermission (lisp (-> String) (k) (cl:cdr k))))))

  (declare %principals->kernel ((List Principal) -> eff:RawVal))
  (define (%principals->kernel ps)
    (match ps
      ((Nil) (lisp (-> eff:RawVal) () cl:nil))
      ((Cons h rest)
       (let ((hk (%principal->kernel h))
             (rk (%principals->kernel rest)))
         (lisp (-> eff:RawVal) (hk rk) (cl:cons hk rk))))))

  (declare %kernel->principals (eff:RawVal -> (List Principal)))
  (define (%kernel->principals ks)
    (if (lisp (-> Boolean) (ks) (cl:null ks))
        Nil
        (Cons (%kernel->principal (lisp (-> eff:RawVal) (ks) (cl:car ks)))
              (%kernel->principals (lisp (-> eff:RawVal) (ks) (cl:cdr ks))))))

  (declare %ace->kernel (AclAce -> eff:RawVal))
  (define (%ace->kernel ace)
    (let ((act-k (match (.action ace)
                   ((Allow) (lisp (-> eff:RawVal) () :allow))
                   ((Deny)  (lisp (-> eff:RawVal) () :deny))))
          (prin-k (%principal->kernel (.principal ace)))
          (perm-k (match (.permission ace)
                    ((AllPermissions) (lisp (-> eff:RawVal) () :all))
                    ((Perm s)         (lisp (-> eff:RawVal) (s) (cl:cons :perm s))))))
      (lisp (-> eff:RawVal) (act-k prin-k perm-k) (cl:list act-k prin-k perm-k))))

  (declare %aces->kernel ((List AclAce) -> eff:RawVal))
  (define (%aces->kernel aces)
    (match aces
      ((Nil) (lisp (-> eff:RawVal) () cl:nil))
      ((Cons h rest)
       (let ((hk (%ace->kernel h))
             (rk (%aces->kernel rest)))
         (lisp (-> eff:RawVal) (hk rk) (cl:cons hk rk))))))

  (declare %lineage->kernel ((List (List AclAce)) -> eff:RawVal))
  (define (%lineage->kernel acl-lineage)
    (match acl-lineage
      ((Nil) (lisp (-> eff:RawVal) () cl:nil))
      ((Cons h rest)
       (let ((hk (%aces->kernel h))
             (rk (%lineage->kernel rest)))
         (lisp (-> eff:RawVal) (hk rk) (cl:cons hk rk))))))

  (declare %kernel-decision->opt (eff:RawVal -> (Optional AclDecision)))
  (define (%kernel-decision->opt dec)
    (cond
      ((lisp (-> Boolean) (dec) (cl:eq dec :allowed)) (Some AclAllowed))
      ((lisp (-> Boolean) (dec) (cl:eq dec :denied))  (Some AclDenied))
      (True None)))

  (declare %eval-acl-list-opt ((List AclAce) * (List Principal) * String -> (Optional AclDecision)))
  (define (%eval-acl-list-opt aces principals permission)
    "Evaluate a single node's ACE list via ACL2 guard-verified `eval-acl-list-opt`."
    (let ((ak (%aces->kernel aces))
          (pk (%principals->kernel principals)))
      (%kernel-decision->opt
       (lisp (-> eff:RawVal) (ak pk permission)
         (mandrill-formal-kernels:eval-acl-list-opt ak pk permission)))))

  (declare %eval-acl-lineage-opt ((List (List AclAce)) * (List Principal) * String -> (Optional AclDecision)))
  (define (%eval-acl-lineage-opt acl-lineage principals permission)
    "Evaluate child-to-root ACL lineage via ACL2 guard-verified `eval-acl-lineage-opt`."
    (let ((lk (%lineage->kernel acl-lineage))
          (pk (%principals->kernel principals)))
      (%kernel-decision->opt
       (lisp (-> eff:RawVal) (lk pk permission)
         (mandrill-formal-kernels:eval-acl-lineage-opt lk pk permission)))))

  (declare acl-permits? ((List AclAce) * (List Principal) * String -> AclDecision))
  (define (acl-permits? aces principals permission)
    (eff:opt-or AclDenied (%eval-acl-list-opt aces principals permission)))

  (declare acl-permits-lineage? ((ResourceNode :n) (HasAcl :n) => :n * (List Principal) * String -> AclDecision))
  (define (acl-permits-lineage? resource principals permission)
    (eff:opt-or AclDenied
                (%eval-acl-lineage-opt (map resource-acl (lineage resource)) principals permission)))

  (declare principals-allowed-by-permission ((ResourceNode :n) (HasAcl :n) => :n * String -> (List Principal)))
  (define (principals-allowed-by-permission resource permission)
    "Compute principals allowed `permission` via ACL2 guard-verified `principals-allowed-by-permission-lineage`."
    (let ((lk (%lineage->kernel (map resource-acl (lineage resource)))))
      (%kernel->principals
       (lisp (-> eff:RawVal) (lk permission)
         (mandrill-formal-kernels:principals-allowed-by-permission-lineage lk permission)))))

  ;; Pyramid 2.0 ISecurityPolicy & IdentitySecurityPolicy ----------------------

  (define-class (ISecurityPolicy :pol :r)
    (policy-identity
     (:pol * (MerRequest :ctx) -> (eff:Effect :r MerError (Optional id:IdentityAuthContext))))
    (policy-authenticated-userid
     (:pol * (MerRequest :ctx) -> (eff:Effect :r MerError (Optional id:IdentityUserId))))
    (policy-effective-principals
     (:pol * (MerRequest :ctx) -> (eff:Effect :r MerError (List Principal))))
    (policy-permits?
     (:pol * (MerRequest :ctx) * (List (List AclAce)) * String
      -> (eff:Effect :r MerError AclDecision)))
    (policy-remember
     (:pol * (MerRequest :ctx) * String * String
      -> (eff:Effect :r MerError (List srv:HeaderPair))))
    (policy-forget
     (:pol * (MerRequest :ctx) -> (eff:Effect :r MerError (List srv:HeaderPair)))))

  (declare identity-security-policy (UFix * UFix -> (Result MerError IdentitySecurityPolicy)))
  (define (identity-security-policy max-cookie-bytes max-token-bytes)
    (cond
      ((== max-cookie-bytes 0)
       (Err (HttpInternalServerError "identity-security-policy: max-cookie-bytes must be >= 1")))
      ((== max-token-bytes 0)
       (Err (HttpInternalServerError "identity-security-policy: max-token-bytes must be >= 1")))
      (True
       (Ok (IdentitySecurityPolicy max-cookie-bytes max-token-bytes)))))

  (declare identity-security-policy-from-budget (eff:RawVal -> (Result MerError IdentitySecurityPolicy)))
  (define (identity-security-policy-from-budget budget-plist)
    "Derive `IdentitySecurityPolicy` cookie & CSRF token byte caps mathematically from `verified-budget`."
    (let ((cookie-cap (lisp (-> UFix) (budget-plist)
                        (effect-budget:budget-identity-cap-bytes budget-plist)))
          (token-cap  (lisp (-> UFix) (budget-plist)
                        (effect-budget:budget-identity-cap-bytes budget-plist :divisor 2))))
      (identity-security-policy cookie-cap token-cap)))

  (define %policy-bag-key "mer:cfg:policy")

  (declare request-security-policy ((MerRequest :ctx) -> (Optional IdentitySecurityPolicy)))
  (define (request-security-policy req)
    (match (request-reified-get req %policy-bag-key)
      ((None) None)
      ((Some raw) (Some (lisp (-> IdentitySecurityPolicy) (raw) raw)))))

  (declare request-bind-security-policy ((MerRequest :ctx) * IdentitySecurityPolicy -> Unit))
  (define (request-bind-security-policy req policy)
    (request-reified-set req %policy-bag-key (lisp (-> eff:RawVal) (policy) policy)))

  (define (%authenticate-request-optional req)
    (match (%request-auth-credential req)
      ((None) (eff:eff-succeed None))
      ((Some cred)
       (eff:eff-catch-all
        (eff:eff-map Some (id:identity-authenticate-cookie cred))
        (fn (err)
          (if (id:identity-error-unauthorized? err)
              (eff:eff-succeed None)
              (eff:eff-fail (%identity-error->mer-error err))))))))

  (define (%eval-anonymous-acl acl-lineage permission)
    (eff:opt-or AclDenied (%eval-acl-lineage-opt acl-lineage (singleton Everyone) permission)))

  (declare %auth-ctx-principals (id:IdentityAuthContext -> (List Principal)))
  (define (%auth-ctx-principals ctx)
    "Build full Pyramid effective principals from `IdentityAuthContext`, including lowercased
     DB roles (`identity_rs` stores uppercase `NormalizedName`) and live DB permissions."
    (let ((role-principals (map (fn (r) (PrincipalRole (str:downcase r))) (id:auth-ctx-roles ctx)))
          (perm-principals (map PrincipalPermission (id:auth-ctx-permissions ctx))))
      (Cons Everyone
            (Cons Authenticated
                  (Cons (PrincipalUser (id:identity-user-id-raw (id:auth-ctx-user-id ctx)))
                        (append role-principals perm-principals))))))

  (define-instance (eff:HasIdentity :r => ISecurityPolicy IdentitySecurityPolicy :r)
    (define (policy-identity _pol req)
      (%authenticate-request-optional req))

    (define (policy-authenticated-userid pol req)
      (eff:eff-map (fn (opt) (map id:auth-ctx-user-id opt)) (policy-identity pol req)))

    (define (policy-effective-principals pol req)
      (eff:eff-map
       (fn (opt)
         (match opt
           ((None)     (singleton Everyone))
           ((Some ctx) (%auth-ctx-principals ctx))))
       (policy-identity pol req)))

    (define (policy-permits? _pol req acl-lineage permission)
      (cond
        ((permission-is-anonymous? permission) (eff:eff-succeed AclAllowed))
        ((eff:str-empty? permission)           (eff:eff-succeed AclDenied))
        (True
         (match (%request-auth-credential req)
           ((None) (eff:eff-succeed (%eval-anonymous-acl acl-lineage permission)))
           ((Some _cred)
            (do
              (auth-opt <- (%authenticate-request-optional req))
              (match auth-opt
                ((None) (eff:eff-succeed (%eval-anonymous-acl acl-lineage permission)))
                ((Some ctx)
                 (do
                   ;; Live DB `effect_identity_role_claims` + TOCTOU `policy_revision` check,
                   ;; combined strictly by ACL2 guard-verified `policy-permits-decision`.
                   (db-res <- (id:identity-authorize-live-permission
                               (id:auth-ctx-user-id ctx) permission (id:auth-ctx-policy-revision ctx)))
                   (let base-principals = (%auth-ctx-principals ctx))
                   (let lk = (%lineage->kernel acl-lineage))
                   (let pk = (%principals->kernel base-principals))
                   (let db-status-k =
                     (match db-res
                       ((Ok _)                        (lisp (-> eff:RawVal) () :ok))
                       ((Err (id:IdentityConflict _)) (lisp (-> eff:RawVal) () :conflict))
                       ((Err (id:IdentityUnauthorized _)) (lisp (-> eff:RawVal) () :unauthorized))
                       ((Err (id:IdentityForbidden _)) (lisp (-> eff:RawVal) () :forbidden))
                       ((Err _)                       (lisp (-> eff:RawVal) () :other-error))))
                   (let dec-k =
                     (lisp (-> eff:RawVal) (permission no-permission-required db-status-k lk pk)
                       (mandrill-formal-kernels:policy-permits-decision
                        permission no-permission-required cl:t cl:t db-status-k lk pk)))
                   (cond
                     ((lisp (-> Boolean) (dec-k) (cl:eq dec-k :allowed))
                      (eff:eff-succeed AclAllowed))
                     ((lisp (-> Boolean) (dec-k) (cl:eq dec-k :denied))
                      (eff:eff-succeed AclDenied))
                     ((lisp (-> Boolean) (dec-k) (cl:eq dec-k :http-409-conflict))
                      (match db-res
                        ((Err (id:IdentityConflict msg)) (eff:eff-fail (HttpConflict msg)))
                        (_ (eff:eff-fail (HttpConflict "policy revision conflict")))))
                     (True
                      (match db-res
                        ((Err other) (eff:eff-fail (%identity-error->mer-error other)))
                        (_ (eff:eff-succeed AclDenied))))))))))))))

    (define (policy-remember _pol _req email password)
      (eff:eff-map
       (fn (set-cookie) (singleton (srv:make-header-pair "Set-Cookie" set-cookie)))
       (eff:eff-map-error %identity-error->mer-error
                          (id:identity-login email password))))

    (define (policy-forget _pol req)
      (let ((cred (eff:opt-or "" (%request-auth-credential req))))
        (eff:eff-map
         (fn (clear-cookie) (singleton (srv:make-header-pair "Set-Cookie" clear-cookie)))
         (eff:eff-map-error %identity-error->mer-error
                            (id:identity-logout cred))))))

  ;; Imperative Authorization Check --------------------------------------------

  (declare has-permission ((ISecurityPolicy :pol :r) (ResourceNode :res) (HasAcl :res) => :pol * (MerRequest :ctx) * :res * String -> (eff:Effect :r MerError AclDecision)))
  (define (has-permission policy req context permission)
    (policy-permits? policy req (map resource-acl (lineage context)) permission))

  ;; CSRF Options, Same-Origin Check, & Method+URI-Bound ProtectedRequestGrant -

  (define %csrf-opts-bag-key "mer:cfg:csrf-options")

  (declare default-csrf-options (Void -> CsrfOptions))
  (define (default-csrf-options) (CsrfOptions True True "X-CSRF-Token" "csrf_token"))

  (declare request-bind-csrf-options ((MerRequest :ctx) * CsrfOptions -> Unit))
  (define (request-bind-csrf-options req opts)
    "Bind the app's configured `CsrfOptions` onto `req` so views, helpers, and CMS forms share one source of truth."
    (request-reified-set req %csrf-opts-bag-key (lisp (-> eff:RawVal) (opts) opts)))

  (declare request-csrf-options ((MerRequest :ctx) -> CsrfOptions))
  (define (request-csrf-options req)
    "Read the app's configured `CsrfOptions` from `req`, falling back to `default-csrf-options`."
    (match (request-reified-get req %csrf-opts-bag-key)
      ((Some raw) (lisp (-> CsrfOptions) (raw) raw))
      ((None)     (default-csrf-options))))

  (declare %make-csrf-options (Boolean * Boolean * String * String -> (Result MerError CsrfOptions)))
  (define (%make-csrf-options require? check-origin? header-name param-name)
    (cond
      ((eff:str-empty? header-name)
       (Err (HttpInternalServerError "csrf-options: header-name must not be empty")))
      ((eff:str-empty? param-name)
       (Err (HttpInternalServerError "csrf-options: param-name must not be empty")))
      (True
       (Ok (CsrfOptions require? check-origin? header-name param-name)))))

  (declare check-csrf-origin ((MerRequest :ctx) -> (eff:Effect :r MerError Unit)))
  (define (check-csrf-origin req)
    "Validate same-origin per RFC 3986 authority rules in Rust `mandrill_server_check_same_origin`."
    (do
      (raw-host <- (eff:eff-from-optional
                    (fn () (HttpForbidden "CSRF origin check failed: missing Host header"))
                    (req-header req "host")))
      (_ <- (eff:require-non-empty raw-host
                                   (HttpForbidden "CSRF origin check failed: empty Host header")))
      (source-url <- (eff:eff-from-optional
                      (fn () (HttpForbidden "CSRF origin check failed: missing Origin and Referer headers"))
                      (match (req-header req "origin")
                        ((Some orig) (Some orig))
                        ((None)      (req-header req "referer")))))
      (eff:require (srv:server-check-same-origin raw-host source-url)
                   (HttpForbidden
                    "CSRF origin check failed: Origin/Referer authority does not match Host"))))

  (declare %non-empty-opt ((Optional String) -> (Optional String)))
  (define (%non-empty-opt opt)
    (match opt
      ((Some s) (if (eff:non-empty? s) (Some s) None))
      ((None)   None)))

  (declare %extract-form-csrf-token (CsrfOptions * (MerRequest :ctx) -> (Optional String)))
  (define (%extract-form-csrf-token opts req)
    (match (req-header req "content-type")
      ((None) None)
      ((Some ct) (srv:server-form-param ct (req-body req) (.param-name opts)))))

  (declare %extract-csrf-token-with-source (CsrfOptions * (MerRequest :ctx) -> (Tuple String (Tuple String (Optional String)))))
  (define (%extract-csrf-token-with-source opts req)
    "Extract CSRF token and report exact delivery channel `(header-name, (param-name, token-opt))`
for the ACL2 Domain 8 `csrf-verify-decision` kernel."
    (match (%non-empty-opt (req-header req (.header-name opts)))
      ((Some tok) (Tuple (.header-name opts) (Tuple "" (Some tok))))
      ((None)
       (match (%non-empty-opt (request-query-param req (.param-name opts)))
         ((Some tok) (Tuple "" (Tuple (.param-name opts) (Some tok))))
         ((None)
          (match (%non-empty-opt (%extract-form-csrf-token opts req))
            ((Some tok) (Tuple "" (Tuple (.param-name opts) (Some tok))))
            ((None)     (Tuple "" (Tuple "" None)))))))))

  (declare %csrf-precheck-via-acl2-kernel (CsrfOptions * String * Boolean * String * String * Boolean -> String))
  (define (%csrf-precheck-via-acl2-kernel opts method-str origin-ok? supplied-hdr supplied-param has-tok?)
    "Evaluate ACL2 guard-verified `mandrill-formal-kernels:csrf-verify-decision` for
method/require/same-origin/header-or-param delivery before invoking Rust cryptographic HMAC check."
    (let ((req? (.require opts))
          (chk? (.check-origin opts))
          (hname (.header-name opts))
          (pname (.param-name opts)))
      (lisp (-> String) (req? chk? hname pname method-str origin-ok? supplied-hdr supplied-param has-tok?)
        (cl:let* ((m-kw (cl:intern (cl:string-upcase method-str) :keyword))
                  (tok-triple (cl:if has-tok? (cl:list "sess" m-kw "/uri") cl:nil))
                  (decision (mandrill-formal-kernels:csrf-verify-decision
                             (cl:list req? chk? hname pname)
                             m-kw origin-ok? supplied-hdr supplied-param
                             tok-triple "sess" "/uri")))
          (cl:case decision
            (:allowed                 "allowed")
            (:forbidden-origin        "forbidden-origin")
            (:forbidden-missing-token "forbidden-missing-token")
            (cl:otherwise             "forbidden-invalid-token"))))))

  (declare check-csrf-token (eff:HasIdentity :r => CsrfOptions * (MerRequest :ctx) -> (eff:Effect :r MerError id:ProtectedRequestGrant)))
  (define (check-csrf-token opts req)
    (do
      (cred <- (eff:eff-from-optional
                (fn () (HttpUnauthorized "CSRF verification requires an authenticated session cookie"))
                (%request-auth-credential req)))
      (let (Tuple supplied-hdr (Tuple supplied-param tok-opt)) = (%extract-csrf-token-with-source opts req))
      (let method-str = (srv:server-method->string (request-method req)))
      (let has-tok? = (match tok-opt ((Some _) True) ((None) False)))
      (let precheck = (%csrf-precheck-via-acl2-kernel
                       opts method-str True supplied-hdr supplied-param has-tok?))
      (_ <- (cond
              ((== precheck "forbidden-missing-token")
               (eff:eff-fail (HttpForbidden "CSRF verification failed: missing CSRF token")))
              ((== precheck "forbidden-invalid-token")
               (eff:eff-fail (HttpForbidden "CSRF verification failed: invalid CSRF token")))
              (True (eff:eff-unit))))
      (tok <- (eff:eff-from-optional
               (fn () (HttpForbidden "CSRF verification failed: missing CSRF token"))
               tok-opt))
      (_ <- (eff:require-non-empty tok (HttpForbidden "CSRF verification failed: empty CSRF token")))
      (eff:eff-map-error
       %identity-error->mer-error
       (id:identity-verify-csrf cred method-str (request-path req) tok))))

  (declare new-csrf-token (eff:HasIdentity :r => (MerRequest :ctx) * String * String -> (eff:Effect :r MerError String)))
  (define (new-csrf-token req target-method target-uri)
    (do
      (cred <- (eff:eff-from-optional
                (fn () (HttpUnauthorized "new-csrf-token requires an authenticated session cookie"))
                (%request-auth-credential req)))
      (eff:eff-map-error
       %identity-error->mer-error
       (id:identity-mint-csrf cred target-method target-uri))))

  (declare get-csrf-token (eff:HasIdentity :r => (MerRequest :ctx) * String * String -> (eff:Effect :r MerError String)))
  (define (get-csrf-token req target-method target-uri)
    (let ((cache-key (eff:cat "mer:csrf:" target-method ":" target-uri)))
      (match (request-reified-get req cache-key)
        ((Some raw-tok) (eff:eff-succeed (lisp (-> String) (raw-tok) raw-tok)))
        ((None)
         (do
           (tok <- (new-csrf-token req target-method target-uri))
           (_ <- (eff:eff-sync (fn () (request-reified-set req cache-key (lisp (-> eff:RawVal) (tok) tok)))))
           (eff:eff-succeed tok))))))

  ;; Protected Mutating View Enforcer (Negative Proof #15) ---------------------

  (declare protected-mutating-view
           (eff:HasIdentity :r
            => CsrfOptions
               * ((MerRequest :ctx) * id:ProtectedRequestGrant -> (eff:Effect :r MerError (ring:RingResponse :r)))
            -> ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r)))))
  (define (protected-mutating-view csrf-opts handler)
    "Enforces `ProtectedRequestGrant` statically on mutating handlers (Negative Proof #15)."
    (fn (req)
      (do
        (_ <- (if (csrf-check-origin? csrf-opts) (check-csrf-origin req) (eff:eff-unit)))
        (grant <- (check-csrf-token csrf-opts req))
        (handler req grant)))))
