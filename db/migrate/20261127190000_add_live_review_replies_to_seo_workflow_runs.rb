class AddLiveReviewRepliesToSeoWorkflowRuns < ActiveRecord::Migration[8.1]
  def up
    add_column :seo_workflow_runs, :run_key, :string, default: "", null: false
    add_column :seo_workflow_runs, :review_binding, :text
    remove_index :seo_workflow_runs, name: :index_seo_workflow_runs_on_period_identity
    add_index :seo_workflow_runs, %i[site_id template_key site_host period_on run_key],
      unique: true, name: :index_seo_workflow_runs_on_period_identity
  end

  def down
    if connection.select_value("SELECT 1 FROM seo_workflow_runs WHERE run_key <> '' LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Live review drafts must be retained."
    end

    remove_index :seo_workflow_runs, name: :index_seo_workflow_runs_on_period_identity
    add_index :seo_workflow_runs, %i[site_id template_key site_host period_on],
      unique: true, name: :index_seo_workflow_runs_on_period_identity
    remove_columns :seo_workflow_runs, :run_key, :review_binding
  end
end
