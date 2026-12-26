;;;; examples_cl/full_stack_cafe/migrations.lisp
;;;;
;;;; 1. Reversible Turso MVCC migrations (auto-derived native `ALTER TABLE DROP COLUMN`,)
;;;;    including locale-keyed menu translations (`cafe_menu_item_translations`).
;;;; 2. External BCP-47 `PinnedCatalog` (`locales/*.json`) with compile-time checked
;;;;    `{param}` contracts.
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
       (:add-column :cafe-pickup-orders :total-price-cents :integer :not-null :default 0)))
  (4 :normalize-menu-item-translations
     "CREATE TABLE cafe_menu_item_translations (
        item_slug TEXT NOT NULL REFERENCES cafe_menu_items(slug) ON DELETE CASCADE,
        locale TEXT NOT NULL,
        name TEXT NOT NULL,
        description TEXT NOT NULL,
        PRIMARY KEY (item_slug, locale)
      );
      INSERT INTO cafe_menu_item_translations (item_slug, locale, name, description)
      SELECT slug, 'en-US', name_en, description_en FROM cafe_menu_items;
      INSERT INTO cafe_menu_item_translations (item_slug, locale, name, description)
      SELECT slug, 'fr', name_fr, description_fr FROM cafe_menu_items;
      INSERT INTO cafe_menu_item_translations (item_slug, locale, name, description)
      SELECT slug, 'fr-CA', name_fr, description_fr FROM cafe_menu_items;
      ALTER TABLE cafe_menu_items DROP COLUMN name_en;
      ALTER TABLE cafe_menu_items DROP COLUMN name_fr;
      ALTER TABLE cafe_menu_items DROP COLUMN description_en;
      ALTER TABLE cafe_menu_items DROP COLUMN description_fr;"
     :down "ALTER TABLE cafe_menu_items ADD COLUMN name_en TEXT NOT NULL DEFAULT '';
      ALTER TABLE cafe_menu_items ADD COLUMN name_fr TEXT NOT NULL DEFAULT '';
      ALTER TABLE cafe_menu_items ADD COLUMN description_en TEXT NOT NULL DEFAULT '';
      ALTER TABLE cafe_menu_items ADD COLUMN description_fr TEXT NOT NULL DEFAULT '';
      UPDATE cafe_menu_items SET
        name_en = COALESCE((SELECT t.name FROM cafe_menu_item_translations t WHERE t.item_slug = cafe_menu_items.slug AND t.locale = 'en-US'), ''),
        name_fr = COALESCE((SELECT t.name FROM cafe_menu_item_translations t WHERE t.item_slug = cafe_menu_items.slug AND t.locale = 'fr'), ''),
        description_en = COALESCE((SELECT t.description FROM cafe_menu_item_translations t WHERE t.item_slug = cafe_menu_items.slug AND t.locale = 'en-US'), ''),
        description_fr = COALESCE((SELECT t.description FROM cafe_menu_item_translations t WHERE t.item_slug = cafe_menu_items.slug AND t.locale = 'fr'), '');
      DROP TABLE cafe_menu_item_translations;"))

;;; 2. External 3-Locale BCP-47 i18n Catalog (`locales/{en-US,fr,fr-CA}.json`)
;;;    `{placeholders}` are auto-inferred and cross-checked across locales at compile time.

(def-i18n-catalog *cafe-i18n*
  :default :en-US
  :dir     "locales/"
  :system  :full-stack-cafe)

;;; 3. Compile-Time Verified Vite Asset Manifest (`public/static/manifest.json`)

(web:def-vite-manifest *cafe-vite*
  :dir        "public/static/"
  :system     :full-stack-cafe
  :url-prefix "/static")
