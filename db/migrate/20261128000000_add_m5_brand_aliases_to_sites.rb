class AddM5BrandAliasesToSites < ActiveRecord::Migration[8.1]
  def change
    add_column :sites, :m5_brand_aliases, :jsonb, default: {}, null: false
  end
end
