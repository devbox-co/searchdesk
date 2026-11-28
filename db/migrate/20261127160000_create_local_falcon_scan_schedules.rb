class CreateLocalFalconScanSchedules < ActiveRecord::Migration[8.1]
  def change
    create_table :local_falcon_scan_schedules do |t|
      t.references :site, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.references :keyword, null: false, foreign_key: { on_delete: :cascade }
      t.references :approved_by, null: false, foreign_key: { to_table: :users, on_delete: :cascade }
      t.string :keyword_phrase, null: false
      t.string :connection_revision, null: false
      t.string :approval_revision, null: false
      t.string :frequency, null: false
      t.integer :grid_size, null: false
      t.decimal :radius, precision: 5, scale: 2, null: false
      t.integer :credit_limit, null: false
      t.date :next_due_on, null: false
      t.boolean :enabled, default: true, null: false
      t.string :last_outcome
      t.date :last_checked_on
      t.timestamps
      t.index %i[enabled next_due_on]
    end
  end
end
