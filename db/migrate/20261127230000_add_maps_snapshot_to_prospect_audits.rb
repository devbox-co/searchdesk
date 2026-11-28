class AddMapsSnapshotToProspectAudits < ActiveRecord::Migration[8.1]
  def change
    add_reference :prospect_audits, :maps_snapshot, foreign_key: { to_table: :source_snapshots, on_delete: :nullify }
  end
end
