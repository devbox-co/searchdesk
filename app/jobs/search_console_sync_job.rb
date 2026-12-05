class SearchConsoleSyncJob < ApplicationJob
  queue_as :default

  def perform(connection_id = nil, scheduled: false)
    if connection_id
      connection = SearchConsoleConnection.find_by(id: connection_id)
      if connection && SearchConsole::Client.for_site(connection.site).configured? &&
          SearchConsole::Synchronizer.call(connection, scheduled: scheduled)
        CompetingPageSyncJob.perform_later(connection.id) if SearchConsole::DailyPositions.country_for(connection.site)
      end
    else
      SearchConsoleGrant.where("expires_at < ?", Time.current).delete_all
      SearchConsoleConnection.due_for_sync.includes(:site).find_each do |connection|
        self.class.perform_later(connection.id, scheduled: true) if SearchConsole::Client.for_site(connection.site).configured?
      end
    end
  end
end
