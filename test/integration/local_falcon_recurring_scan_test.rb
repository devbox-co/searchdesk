require "test_helper"
require "active_support/testing/constant_stubbing"

class LocalFalconRecurringScanTest < ActionDispatch::IntegrationTest
  include ActiveSupport::Testing::ConstantStubbing
  include ActiveJob::TestHelper

  PLACE = "ChIJrecurringfixture"
  REPORT = "abcd0123456789a"

  setup do
    travel_to Time.utc(2026, 7, 1, 9)
    @owner = User.create!(email: "recurring-maps@example.test", password: "recurring-test-password")
    @workspace = Workspace.create!(name: "Maps schedule fixture")
    @membership = @workspace.memberships.create!(user: @owner, role: "owner")
    @site = @workspace.sites.create!(name: "Fixture heating", host: "recurring.example", location: "Bath")
    @keyword = @site.keywords.create!(phrase: "heating repairs")
    @site.create_local_falcon_connection!(status: "connected", place_id: PLACE, verified_name: @site.name,
      access_token: "fixture-access", refresh_token: "fixture-refresh", token_expires_at: 40.days.from_now,
      synced_at: Time.current)
    post login_path, params: { session: { email: @owner.email, password: "recurring-test-password" } }
    @options = { approved: "1", connection_revision: LocalFalcon::ScanCollection.revision(@site),
      keyword_id: @keyword.id, size: "3", radius: "2.5", frequency: "weekly", first_on: "2026-07-02", credit_limit: "9" }
  end

  test "an approved due scan submits once, polls, exports its saved grid, and observes the rolling credit limit" do
    get visibility_maps_path
    assert_select "#maps-scan-settings form[action=?]", recurring_maps_scan_seo_workflows_path
    configure
    plan = LocalFalconScanSchedule.sole
    assert_equal Date.new(2026, 7, 2), plan.next_due_on
    assert @site.seo_workflow_schedules.exists?(template_key: "M1")
    submissions = []
    processing = true
    stub_const(LocalFalcon, :Client, provider(submissions, -> { processing })) do
      travel_to Time.utc(2026, 7, 2, 6, 59)
      LocalFalconRecurringScanJob.perform_now
      assert_empty LocalFalcon::ScanCollection.scope(@site)
      travel 1.minute

      2.times { LocalFalconRecurringScanJob.perform_now }
      receipt = LocalFalcon::ScanCollection.scope(@site).sole
      assert_equal Date.new(2026, 7, 9), plan.reload.next_due_on
      assert_equal 9, plan.credits_reserved(Date.current)
      assert_equal "queued", receipt.metrics.fetch("status")
      post request_maps_scan_seo_workflows_path, params: @options.slice(:keyword_id, :size, :radius)
        .merge(revision: @options[:connection_revision], approved: "1")
      assert_redirected_to source_snapshot_path(receipt)

      LocalFalconScanJob.perform_now(receipt.id, @owner.id)
      LocalFalconScanJob.perform_now(receipt.id, @owner.id)
      assert_equal "pending", receipt.reload.metrics.fetch("status")
      processing = false
      LocalFalconScanJob.perform_now(receipt.id, @owner.id)
      LocalFalconScanJob.perform_now(receipt.id, @owner.id)
      assert_equal "captured", receipt.reload.metrics.fetch("status")
      assert_equal [{ placeId: PLACE, keyword: @keyword.phrase, gridSize: "3", radius: 2.5, measurement: "mi",
        lat: 51.5, lng: -0.5, platform: "google", aiAnalysis: false }], submissions
      get export_evidence_seo_workflows_path
      assert_equal REPORT, JSON.parse(response.body).fetch("maps_grids").sole.fetch("reference")

      travel_to Time.utc(2026, 7, 9, 8)
      LocalFalconRecurringScanJob.perform_now
      assert_equal "credit_limit", plan.reload.last_outcome
      assert_equal receipt.id, LocalFalcon::ScanCollection.scope(@site).sole.id
      assert_equal 0, plan.credits_reserved(Date.new(2026, 8, 1))
      get visibility_maps_path
      assert_select "#maps-scan-settings p", text: /30-day credit limit was reached/
    end
  end

  test "approval is site scoped and pause stops an already-queued submission" do
    configure(approved: "0")
    configure(first_on: "2026-07-01")
    configure(credit_limit: "8")
    configure(connection_revision: "old-revision")
    other = @workspace.sites.create!(name: "Other location", host: "other.example", location: "York")
    configure(keyword_id: other.keywords.create!(phrase: "private keyword").id)
    assert_empty LocalFalconScanSchedule.all

    configure
    travel_to Time.utc(2026, 7, 2, 8)
    LocalFalconRecurringScanJob.perform_now
    receipt = LocalFalcon::ScanCollection.scope(@site).sole
    patch pause_recurring_maps_scan_seo_workflows_path
    assert_not LocalFalconScanSchedule.sole.enabled?
    LocalFalconScanJob.perform_now(receipt.id, @owner.id)
    assert_equal "cancelled", receipt.reload.metrics.fetch("status")
    assert_equal 9, LocalFalconScanSchedule.sole.credits_reserved(Date.current)

    @membership.update!(role: "manager")
    patch recurring_maps_scan_seo_workflows_path, params: { recurring_scan: @options }
    assert_response :forbidden
  end

  test "worker recovery holds ambiguous submissions and skips missed dates without a catch-up charge" do
    configure
    plan = LocalFalconScanSchedule.sole
    travel_to Time.utc(2026, 7, 2, 8)
    LocalFalconRecurringScanJob.perform_now
    receipt = LocalFalcon::ScanCollection.scope(@site).sole
    assert_enqueued_with(job: LocalFalconScanJob, args: [receipt.id, @owner.id])
    clear_enqueued_jobs
    travel 6.minutes
    assert_enqueued_jobs 1, only: LocalFalconScanJob do
      LocalFalconRecurringScanJob.perform_now
      LocalFalconRecurringScanJob.perform_now
    end

    receipt.update!(metrics: receipt.metrics.merge("status" => "submitting"))
    travel 6.minutes
    assert_no_enqueued_jobs(only: LocalFalconScanJob) { LocalFalconRecurringScanJob.perform_now }
    assert_equal "unconfirmed", receipt.reload.metrics.fetch("status")
    assert_equal 9, plan.credits_reserved(Date.current)

    travel_to Time.utc(2026, 7, 10, 8)
    LocalFalconRecurringScanJob.perform_now
    assert_equal "missed", plan.reload.last_outcome
    assert_equal Date.new(2026, 7, 16), plan.next_due_on
    assert_equal receipt.id, LocalFalcon::ScanCollection.scope(@site).sole.id

    @site.local_falcon_connection.update!(ai_grant_revision: SecureRandom.uuid)
    travel_to Time.utc(2026, 7, 16, 8)
    LocalFalconRecurringScanJob.perform_now
    assert_not plan.reload.enabled?
    assert_equal "approval_changed", plan.last_outcome
  end

  private

  def configure(**overrides)
    patch recurring_maps_scan_seo_workflows_path, params: { recurring_scan: @options.merge(overrides) }
    assert_redirected_to setup_seo_workflows_path(maps_schedule: "1", anchor: "M1")
  end

  def provider(submissions, processing)
    location = { "place_id" => PLACE, "platform" => "google", "url" => "https://recurring.example/",
      "lat" => "51.5", "lng" => "-0.5" }
    result = { "report_key" => REPORT, "place_id" => PLACE, "keyword" => @keyword.phrase,
      "date" => "07/02/2026", "platform" => "google", "grid_size" => "3", "radius" => "2.5",
      "measurement" => "mi", "lat" => "51.5", "lng" => "-0.5", "arp" => "3.0", "solv" => "77.78",
      "data_points" => 9.times.map { |i| { "lat" => 51.5 + i * 0.01, "lng" => -0.5, "rank" => "3" } } }
    Class.new(LocalFalcon::Client) do
      define_method(:open_session) { |*| self }
      define_method(:call_rpc) do |_method, input|
        data = case input.fetch(:name)
        when "listAllLocalFalconLocations" then { "locations" => [location] }
        when "runLocalFalconScan"
          submissions << input.fetch(:arguments)
          { "success" => true, "report_key" => REPORT }
        when "getLocalFalconReport" then processing.call ? { "_mcp_status" => "processing" } : result
        else raise "Unexpected provider operation"
        end
        [{ "structuredContent" => data }, {}]
      end
    end
  end
end
