class AddMapsVisibilityAlerts < ActiveRecord::Migration[8.1]
  def change
    add_column :sites, :m1_solv_drop_threshold, :decimal, precision: 5, scale: 2
    add_column :sites, :m1_rank_drop_threshold, :decimal, precision: 5, scale: 2
    add_column :seo_workflow_notifications, :comparison_key, :string, default: "", null: false
    add_index :seo_workflow_notifications, %i[seo_workflow_run_id kind comparison_key],
      unique: true, name: :index_seo_workflow_notifications_on_comparison
    remove_index :seo_workflow_notifications, %i[seo_workflow_run_id kind],
      unique: true, name: :index_seo_workflow_notifications_on_event
  end
end
