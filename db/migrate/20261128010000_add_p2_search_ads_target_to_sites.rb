class AddP2SearchAdsTargetToSites < ActiveRecord::Migration[8.1]
  def change
    add_column :sites, :p2_search_ads_target, :jsonb, default: {}, null: false
  end
end
