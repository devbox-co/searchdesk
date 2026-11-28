require "test_helper"
require "open3"
require "tempfile"

class BusinessProfileJsonImportTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    travel_to Time.utc(2026, 11, 28, 14)
    @owner = User.create!(email: "gbp-json-owner@example.test", password: "fixture-import-password")
    @site = site_for(@owner, "harbour-bikes.example")
    @foreign = site_for(@owner, "hill-bikes.example")
    @fixture = Rails.root.join("test/fixtures/files/business_profile_harbour_bikes.json")
    login(@owner)
  end

  test "an owner previews coverage, confirms a receipt once and downloads a dated GBP note" do
    get seo_workflows_path
    assert_select "#workflow-evidence a[href=?]", business_profile_json_seo_workflows_path, text: "Import Business Profile JSON"
    get business_profile_json_seo_workflows_path
    assert_response :success
    assert_select "form[action=?] input[type=file]", preview_business_profile_json_seo_workflows_path

    assert_no_difference -> { @site.source_snapshots.count } do
      preview
      assert_response :success
      assert_select "h2", text: "Listing preview"
      assert_select "dd", text: "Harbour Bikes Fixture"
      assert_select "dd", text: "locations/123456789"
      assert_select "dd", text: "Returned empty", count: 2
      assert_select "dd", text: "Unavailable in this export", count: 1
      assert_not_includes response.body, "PRIVATE_FIXTURE_SENTINEL"
    end
    token = preview_token
    assert_no_difference -> { @site.source_snapshots.count } do
      save(token, confirmed: "0")
      assert_redirected_to business_profile_json_seo_workflows_path
    end
    assert_difference -> { @site.source_snapshots.count }, 1 do
      assert_no_enqueued_jobs { save(token) }
    end
    receipt = @site.source_snapshots.sole
    assert_redirected_to source_snapshot_path(receipt)
    assert_includes receipt.external_id, Digest::SHA256.file(@fixture).hexdigest
    assert_equal Date.new(2026, 11, 26), receipt.observed_on
    assert_equal "unavailable", receipt.metrics.dig("fields", "address")
    follow_redirect!
    assert_select "h1", text: "Business Profile JSON import"
    assert_select "dd", text: "Harbour Bikes Fixture"

    assert_no_difference -> { @site.source_snapshots.count } do
      preview(day: "2026-11-27")
      assert_response :success
      save(preview_token)
      assert_redirected_to source_snapshot_path(receipt)
    end
    notes = download_entries
    title = "Searchdesk Business Profile JSON import 2026-11-26 #{receipt.id}"
    assert_includes notes.fetch("wiki/gbp/_index.md"), "[[#{title}]]"
    note = notes.fetch("wiki/gbp/#{title}.md")
    ["Harbour Bikes Fixture", "Address · Unavailable in this export", "Phone · Returned empty",
      "Categories · Supplied", source_snapshot_path(receipt)].each { |item| assert_includes note, item }
    assert_equal 1, notes.keys.count { |path| path.include?("Business Profile JSON import") }
    assert_not_includes notes.to_json, "PRIVATE_FIXTURE_SENTINEL"
  end

  test "another workspace cannot upload a mismatched location, replay the preview or open the receipt" do
    preview
    token = preview_token
    save(token)
    receipt = @site.source_snapshots.sole
    post select_site_path(@foreign)
    assert_no_difference -> { SourceSnapshot.count } do
      preview
      assert_response :unprocessable_content
      assert_includes response.body, "does not match the website and listing of the selected site"
      assert_not_includes response.body, "Harbour Bikes Fixture"
      save(token)
      assert_redirected_to business_profile_json_seo_workflows_path
      follow_redirect!
      assert_includes response.body, "preview expired or the selected workspace changed"
    end
    get source_snapshot_path(receipt)
    assert_response :not_found
  end

  test "a different connected location on the same website is rejected" do
    other = site_for(@owner, @site.host)
    other.create_business_profile_connection!(site_host: other.host, account_id: "987", location_id: "654",
      refresh_token: "fixture-token", grant_revision: "fixture-revision")
    post select_site_path(other)
    preview
    assert_response :unprocessable_content
    assert_includes response.body, "does not match the website and listing of the selected site"
    assert_empty other.source_snapshots
  end

  test "a malformed export and modified or stale preview cannot create receipts" do
    Tempfile.create(["malformed-gbp", ".json"]) do |file|
      file.write("{")
      file.flush
      preview(file: file.path)
      assert_response :unprocessable_content
      assert_includes response.body, "file is not valid JSON"
    end
    preview
    token = preview_token
    assert_no_difference -> { @site.source_snapshots.count } do
      save("broken-#{token}")
      assert_redirected_to business_profile_json_seo_workflows_path
      travel 21.minutes
      save(token)
      assert_redirected_to business_profile_json_seo_workflows_path
    end
  end

  test "viewers cannot preview or save GBP uploads" do
    viewer = User.create!(email: "gbp-json-viewer@example.test", password: "fixture-import-password")
    @site.workspace.memberships.create!(user: viewer, role: "viewer")
    login(viewer)
    get business_profile_json_seo_workflows_path
    assert_response :forbidden
    preview
    assert_response :forbidden
    save("fixture")
    assert_response :forbidden
    assert_empty @site.source_snapshots
  end

  private

  def site_for(user, host)
    workspace = Workspace.create!(name: "GBP JSON fixture")
    workspace.memberships.create!(user: user, role: "owner")
    workspace.sites.create!(name: "Fictional fixture site", host: host, location: "Bath")
  end

  def login(user)
    post login_path, params: { session: { email: user.email, password: "fixture-import-password" } }
  end

  def preview(file: @fixture, day: "2026-11-26")
    post preview_business_profile_json_seo_workflows_path, params: {
      profile_export: Rack::Test::UploadedFile.new(file.to_s, "application/json"), observed_on: day
    }
  end

  def preview_token
    css_select("input[name=preview_token]").sole["value"]
  end

  def save(token, confirmed: "1")
    post save_business_profile_json_seo_workflows_path, params: { preview_token: token, confirmed_profile: confirmed }
  end

  def download_entries
    assert_no_enqueued_jobs { get download_brain_vault_seo_workflows_path }
    assert_response :success
    assert_equal "application/zip", response.media_type
    output, error, status = Open3.capture3("python3", "-c", <<~'PYTHON', stdin_data: response.body, binmode: true)
      import io, json, sys
      from zipfile import ZipFile
      with ZipFile(io.BytesIO(sys.stdin.buffer.read())) as archive:
          print(json.dumps({name.split("/", 1)[1]: archive.read(name).decode()
                            for name in archive.namelist()
                            if "/wiki/gbp/" in name or ("/.raw/" in name and name.endswith(".json"))}))
    PYTHON
    assert status.success?, error
    JSON.parse(output)
  end
end
