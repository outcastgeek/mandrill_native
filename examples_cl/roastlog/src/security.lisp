;;;; security.lisp
(cl:in-package #:roastlog)

;; Root ACL resource: Pyramid evaluates ACEs top-to-bottom from leaf -> parent -> root;
;; first matching (principal, permission) wins; default is Deny (fail-closed!).
(mer:def-acl-resource RoastRoot ((:name :string))
  :name (.name self)
  :acl ((:allow-perms :batches.read :batches.write :batches.score
                      :ops.view :admin.roles :admin.accounts)
        (:allow (:role :admin) :all)
        (:deny :everyone       :admin.roles)
        (:deny :everyone       :admin.accounts)))

(def-fn roast-root-context (-> RoastRoot)
  (RoastRoot "roastlog"))

