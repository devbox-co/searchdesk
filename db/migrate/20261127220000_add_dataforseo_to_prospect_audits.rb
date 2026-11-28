class AddDataforseoToProspectAudits < ActiveRecord::Migration[8.1]
  def change
    change_table :prospect_audits, bulk: true do |t|
      t.string :lookup_provider, null: false, default: "local_seo_data"
      t.string :citation_provider, null: false, default: "local_seo_data"
      t.jsonb :dataforseo_scopes, null: false, default: {}
    end
  end
end
