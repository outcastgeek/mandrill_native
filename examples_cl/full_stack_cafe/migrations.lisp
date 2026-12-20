;;;; examples_cl/full_stack_cafe/migrations.lisp
;;;;
;;;; 1. Reversible Turso MVCC migrations (auto-derived native `ALTER TABLE DROP COLUMN`)
;;;;    matching `examples/full_stack_cafe/database/schema.mojo` 1:1.
;;;; 2. External 3-locale BCP-47 `PinnedCatalog` (`locales/{en-US,fr,fr-CA}.json`) with
;;;;    compile-time checked `{param}` contracts.
;;;; 3. Compile-time verified Vite manifest (`public/static/manifest.json`).

(cl:in-package #:full-stack-cafe)

;;; 1. Reversible Turso MVCC Migrations (Native `DROP COLUMN`) ----------------

(def-migrations *cafe-migrations*
  (1 :create-cafe-menu-items
     (:create-table :cafe-menu-items
       (:id             :integer :pk :autoincrement)
       (:slug           :text    :not-null :unique)
       (:name-en        :text    :not-null)
       (:name-fr        :text    :not-null)
       (:description-en :text    :not-null)
       (:description-fr :text    :not-null)
       (:price-cents    :integer :not-null)))
  (2 :create-cafe-pickup-orders
     (:create-table :cafe-pickup-orders
       (:id        :integer :pk :autoincrement)
       (:username  :text    :not-null)
       (:item-slug :text    :not-null)
       (:status    :text    :not-null)
       (:note      :text    :not-null :default "")))
  (3 :extend-cafe-pickup-orders-customization
     (:do
       (:add-column :cafe-pickup-orders :size              :text    :not-null :default "medium")
       (:add-column :cafe-pickup-orders :temperature       :text    :not-null :default "hot")
       (:add-column :cafe-pickup-orders :milk              :text    :not-null :default "whole")
       (:add-column :cafe-pickup-orders :extra-shot        :integer :not-null :default 0)
       (:add-column :cafe-pickup-orders :quantity          :integer :not-null :default 1)
       (:add-column :cafe-pickup-orders :unit-price-cents  :integer :not-null :default 0)
       (:add-column :cafe-pickup-orders :total-price-cents :integer :not-null :default 0))))

;;; 2. External 3-Locale BCP-47 i18n Catalog (`locales/{en-US,fr,fr-CA}.json`)

(def-i18n-catalog *cafe-i18n*
  :default :en-US
  :dir     "locales/"
  :system  :full-stack-cafe
  :params  ((:footer_meta                      (:mb :any) (:port :any))
            (:btn_order_drink                  (:drink :string))
            (:home_ws_heading                  (:path :string))
            (:auth_signed_in_as                (:user :string))
            (:auth_signin_desc                 (:path :string))
            (:auth_register_desc               (:path :string))
            (:pickup_heading                   (:user :string))
            (:pickup_signed_in_badge           (:user :string))
            (:pickup_stream_link               (:path :string))
            (:pickup_form_desc                 (:orders_path :string) (:collect_path :string))
            (:pickup_rows_one                  (:count :any))
            (:pickup_rows_other                (:count :any))
            (:pickup_order_status_label        (:id :any))
            (:pickup_mark_collected_btn        (:id :any))
            (:pickup_cancel_order_btn          (:id :any))
            (:pickup_cancel_order_confirm      (:id :any))
            (:stream_badge                     (:user :string))
            (:stream_barista_one               (:count :any) (:wait_min :any))
            (:stream_barista_other             (:count :any) (:wait_min :any))
            (:dashboard_operator_badge         (:user :string))
            (:barista_order_progress           (:id :any))
            (:barista_start_preparing          (:id :any))
            (:barista_mark_ready               (:id :any))
            (:barista_start_preparing_confirm  (:id :any))
            (:barista_mark_ready_confirm       (:id :any))
            (:snapshot_heading                 (:service :string))
            (:snapshot_meta                    (:role :string) (:endpoint :string))
            (:probes_json_link                 (:path :string))
            (:console_sse_refresh_btn          (:path :string))
            (:console_sse_connecting           (:path :string))
            (:console_ws_heading               (:path :string))
            (:console_ws_click_prompt          (:path :string))
            (:admin_badge                      (:user :string))
            (:admin_create_role_desc           (:path :string))
            (:admin_rename_role_desc           (:path :string))
            (:admin_delete_role_desc           (:path :string))
            (:admin_role_claims_desc           (:add_path :string) (:remove_path :string))
            (:admin_account_roles_desc         (:assign_path :string) (:revoke_path :string))
            (:admin_account_claims_desc        (:add_path :string) (:remove_path :string))))

;;; 3. Compile-Time Verified Vite Asset Manifest (`public/static/manifest.json`)

(web:def-vite-manifest *cafe-vite*
  :dir        "public/static/"
  :system     :full-stack-cafe
  :url-prefix "/static")
