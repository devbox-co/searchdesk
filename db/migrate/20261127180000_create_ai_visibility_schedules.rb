class CreateAiVisibilitySchedules < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_visibility_schedules do |t|
      t.references :site, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.references :approved_by, null: false, foreign_key: { to_table: :users, on_delete: :cascade }
      t.string :site_host, null: false
      t.string :settings_revision, null: false
      t.string :approval_revision, null: false
      t.date :next_due_on, null: false
      t.boolean :enabled, default: true, null: false
      t.string :paused_reason
      t.timestamps
      t.index %i[enabled next_due_on]
    end
  end
end
