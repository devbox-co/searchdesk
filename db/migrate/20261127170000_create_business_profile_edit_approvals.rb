class CreateBusinessProfileEditApprovals < ActiveRecord::Migration[8.1]
  def change
    create_table :business_profile_edit_approvals do |t|
      t.references :site, null: false, foreign_key: { on_delete: :cascade }
      t.references :baseline, null: false, foreign_key: { to_table: :source_snapshots, on_delete: :cascade }
      t.references :approved_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :site_host, null: false
      t.string :provider, null: false
      t.string :scope_digest, null: false
      t.string :field, null: false
      t.string :before_digest, null: false
      t.string :expected_digest, null: false
      t.datetime :approved_at, null: false
      t.index %i[site_id baseline_id field expected_digest], unique: true, name: :index_profile_edit_approvals_on_expected_edit
      t.index %i[site_id site_host provider scope_digest approved_at], name: :index_profile_edit_approvals_on_scope
    end
  end
end
