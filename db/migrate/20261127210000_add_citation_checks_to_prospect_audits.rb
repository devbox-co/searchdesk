class AddCitationChecksToProspectAudits < ActiveRecord::Migration[8.1]
  def change
    change_table :prospect_audits, bulk: true do |t|
      t.string :citation_status, default: "off", null: false
      t.text :citation_inputs
      t.jsonb :citation_report, default: {}, null: false
      t.references :citation_requested_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.date :citation_requested_on
      t.datetime :citation_started_at
    end
    add_index :prospect_audits, %i[site_id site_host citation_requested_on], unique: true,
      where: "citation_requested_on IS NOT NULL", name: :index_prospect_audits_on_citation_day
  end
end
