class CompetingPageSyncJob < ApplicationJob
  queue_as :default

  def perform(connection_id)
    connection = SearchConsoleConnection.find_by(id: connection_id)
    SearchConsole::CompetingPageSync.call(connection) if connection && SearchConsole::Client.for_site(connection.site).configured?
  end
end
