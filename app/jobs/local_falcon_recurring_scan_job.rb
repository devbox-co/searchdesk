class LocalFalconRecurringScanJob < ApplicationJob
  def perform
    now = Time.current
    LocalFalcon::ScanCollection.recover_recurring!(now: now)
    LocalFalconScanSchedule.where(enabled: true, next_due_on: ..(now.utc.to_date + 1))
      .find_each { |schedule| schedule.dispatch!(now: now) }
  end
end
