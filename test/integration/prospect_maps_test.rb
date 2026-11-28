require "test_helper"
require "active_support/testing/constant_stubbing"

class ProspectMapsTest < ActionDispatch::IntegrationTest
  include ActiveSupport::Testing::ConstantStubbing

  PLACE = "ChIJprospectMaps"
  TERM = "garden designs"
  KEY = "aabbcc112233445"

  setup do
    @owner = User.create!(email: "prospect-maps@example.test", password: "fixture-local-falcon")
    workspace = Workspace.create!(name: "Prospect Maps fixture")
    @membership = workspace.memberships.create!(user: @owner, role: "owner")
    @site = workspace.sites.create!(name: "Fixture Agency", host: "agency.example", location: "Bath")
    @connection = @site.create_local_falcon_connection!(status: "connected", place_id: "ChIJagencyMaps",
      verified_name: @site.name, access_token: "fixture", refresh_token: "fixture", token_expires_at: 2.hours.from_now,
      ai_grant_revision: "maps-fixture", synced_at: Time.current)
    @audit = create_audit("gardens.example")
    post login_path, params: { session: { email: @owner.email, password: "fixture-local-falcon" } }
  end

  test "P1 previews verified scope before approval and renders a private paid grid after one submission" do
    calls = []
    stub_const(LocalFalcon, :Client, fixture_client(calls)) do
      get setup_seo_workflows_path
      assert_select "#P1 a[href=?]", prospect_audits_path(anchor: "workflow-controls-P1")
      get prospect_audit_path(@audit)
      assert_select "form[action^=?]", preview_maps_prospect_audit_path(@audit)
      assert_select "form[action=?]", request_maps_prospect_audit_path(@audit), false
      post preview_maps_prospect_audit_path(@audit), params: { place_id: PLACE, size: 3, radius: 2.5 }
      assert_response :success
      assert_select "#maps-visibility strong", "9 Local Falcon credits"
      assert_select "#maps-visibility", /Garden Studio.*gardens.example/m
      assert_select "#approve-prospect-maps[checked]", false
      approval = css_select("input[name='approval_token']").sole["value"]
      assert_empty @site.source_snapshots

      post request_maps_prospect_audit_path(@audit), params: { approval_token: approval }
      assert_empty @site.source_snapshots
      post request_maps_prospect_audit_path(@audit), params: { approval_token: approval + "x", approved: "1" }
      assert_empty @site.source_snapshots
      assert_empty calls.select { |name, _| name == "runLocalFalconScan" }

      2.times { post request_maps_prospect_audit_path(@audit), params: { approval_token: approval, approved: "1" } }
      receipt = @site.source_snapshots.sole
      assert_equal [@audit.id, 9, "queued"], receipt.metrics.values_at("prospect_audit_id", "credits", "status")
      assert_empty LocalFalcon::ScanCollection.scope(@site)
      assert_equal receipt, LocalFalcon::ScanCollection.daily_receipt(@site, Date.current)
      3.times { LocalFalconScanJob.perform_now(receipt.id, @owner.id) }
      assert_equal "captured", receipt.reload.metrics["status"]
      assert_equal [["runLocalFalconScan", { placeId: PLACE, keyword: TERM, gridSize: "3", radius: 2.5,
        measurement: "mi", lat: 51.5, lng: -0.5, platform: "google", aiAnalysis: false }]],
        calls.select { |name, _| name == "runLocalFalconScan" }
      get prospect_audit_path(@audit)
      assert_select "#maps-visibility .lf-pin", count: 9
      assert_select "#maps-visibility dd", "8 of 9 pins"
      assert_select "#maps-visibility a[href=?]", "https://app.localfalcon.com/reports/view/#{KEY}"
      capture_id = receipt.metrics.fetch("snapshot_id")
      get source_snapshot_path(capture_id)
      assert_response :not_found
      assert_empty SourceSnapshot.visible_for(@site)
      assert_empty LocalFalcon::MapsSummary.scan_scope(@site)

      other_owner = User.create!(email: "other-prospect-owner@example.test", password: "fixture-local-falcon")
      other_workspace = Workspace.create!(name: "Unrelated site")
      other_workspace.sites.create!(name: "Other site", host: "other.example", location: "Bath")
      other_workspace.memberships.create!(user: other_owner, role: "owner")
      post login_path, params: { session: { email: other_owner.email, password: "fixture-local-falcon" } }
      get prospect_audit_path(@audit)
      assert_response :not_found
      post login_path, params: { session: { email: @owner.email, password: "fixture-local-falcon" } }
      @membership.update!(role: "viewer")
      get prospect_audit_path(@audit)
      assert_response :forbidden
      post request_maps_prospect_audit_path(@audit), params: { approval_token: approval, approved: "1" }
      assert_response :forbidden
    end
  end

  test "P1 attaches a matching existing provider grid without reserving credits and rejects a different website" do
    calls = []
    stub_const(LocalFalcon, :Client, fixture_client(calls, existing: true)) do
      post preview_maps_prospect_audit_path(@audit), params: { place_id: "ChIJotherListing", size: 3, radius: 2.5 }
      assert_match(/website does not match/, flash[:alert])
      assert_empty @site.source_snapshots

      post preview_maps_prospect_audit_path(@audit), params: { place_id: PLACE, size: 3, radius: 2.5 }
      assert_redirected_to prospect_audit_path(@audit, anchor: "maps-visibility")
      assert_match(/No credits were used/, flash[:notice])
      assert @audit.reload.maps_snapshot_id
      follow_redirect!
      assert_select "#maps-visibility .lf-pin", count: 9
      assert_select "#approve-prospect-maps", false
      assert_nil LocalFalcon::ScanCollection.daily_receipt(@site, Date.current)
      assert_empty calls.select { |name, _| name == "runLocalFalconScan" }
    end
  end

  test "P1 reuses the selected site's verified M1 grid without a provider connection round trip" do
    audit = create_audit(@site.host)
    report = provider_grid.merge("place_id" => @connection.place_id)
    row = { provider: "Local Falcon", external_id: KEY, keyword: TERM, observed_on: Date.current, title: "Saved grid",
      scope: "Existing Google Maps scan for #{@site.host}. Fixture grid.",
      metrics: { place_id: @connection.place_id, grid_size: 3, radius: 2.5, distance_unit: "mi" } }
    grid = LocalFalcon::ScanGrid.from_report(report, row, @connection.place_id)
    snapshot = @site.source_snapshots.create!(row.merge(map_grid: grid))

    stub_const(LocalFalcon, :Client, Class.new { def initialize = raise("Unexpected provider call") }) do
      get prospect_audit_path(audit)
      assert_select "#maps-visibility .lf-pin", count: 9
      assert_select "#maps-visibility", /Reused a saved grid/
      assert_select "#maps-visibility a[href=?]", source_snapshot_path(snapshot)
      assert_select "#approve-prospect-maps", false
      get prospect_audit_path(@audit)
      assert_select "#maps-visibility .lf-pin", false
    end
  end

  private

  def create_audit(host)
    @site.prospect_audits.create!(site_host: @site.host, target_host: host, business_name: "Garden Studio",
      market: "Bath", keyword: TERM, requested_on: Date.current, requested_by: @owner, website_status: "complete")
  end

  def provider_grid
    { "report_key" => KEY, "place_id" => PLACE, "keyword" => TERM, "date" => Date.current.strftime("%m/%d/%Y"),
      "grid_size" => "3", "radius" => "2.5", "measurement" => "mi", "platform" => "google",
      "lat" => "51.5", "lng" => "-0.5", "arp" => "2.0", "solv" => "88.89",
      "data_points" => 9.times.map { |i| { "lat" => 51.49 + (i / 3) * 0.01, "lng" => -0.51 + (i % 3) * 0.01, "rank" => i == 8 ? "20+" : "2" } } }
  end

  def fixture_client(calls, existing: false)
    grid = provider_grid
    location = { "place_id" => PLACE, "platform" => "google", "url" => "https://gardens.example/",
      "name" => "Garden Studio", "lat" => "51.5", "lng" => "-0.5" }
    Class.new(LocalFalcon::Client) do
      define_method(:open_session) { |*| self }
      define_method(:call_rpc) do |_method, input|
        name, args = input.values_at(:name, :arguments)
        calls << [name, args]
        data = case name
        when "listAllLocalFalconLocations" then { "locations" => [location] }
        when "listLocalFalconScanReports" then { "reports" => existing ? [grid.except("data_points")] : [] }
        when "runLocalFalconScan" then { "success" => true, "report_key" => KEY }
        when "getLocalFalconReport" then grid
        else raise "Unexpected provider operation"
        end
        [{ "structuredContent" => data }, {}]
      end
    end
  end
end
