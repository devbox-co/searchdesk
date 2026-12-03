class AnalyticsSyncJob < ApplicationJob
  queue_as :default

  def perform(id = nil, scheduled: false)
    if id
      connection = AnalyticsConnection.find_by(id: id)
      if connection && Analytics::Client.for_site(connection.site).configured?
        Analytics::Synchronizer.call(connection, scheduled: scheduled)
      end
    else
      AnalyticsGrant.where("expires_at < ?", Time.current).delete_all
      AnalyticsConnection.due_for_sync.includes(:site).find_each do |connection|
        self.class.perform_later(connection.id, scheduled: true) if Analytics::Client.for_site(connection.site).configured?
      end
    end
  end
end
