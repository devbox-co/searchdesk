class CreateCitationFixes < ActiveRecord::Migration[8.1]
  def change
    create_table :citation_fixes do |t|
      t.references :site, null: false, foreign_key: { on_delete: :cascade }
      t.references :source_snapshot, null: false, foreign_key: { on_delete: :cascade }
      t.references :marked_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :directory, null: false
      t.string :issue, null: false
      t.timestamps
      t.index %i[source_snapshot_id directory issue], unique: true, name: :index_citation_fixes_on_finding
    end
  end
end
