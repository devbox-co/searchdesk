require "test_helper"
require "open3"
require "tempfile"

class CitationCsvImportTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    travel_to Time.utc(2026, 11, 26, 12)
    @owner = User.create!(email: "citation-csv-owner@example.test", password: "fixture-citation-password")
    @site = site_for("Harbour Bikes", "harbour-bikes.example")
    login(@owner)
  end

  test "the preview prioritizes E3 findings and confirmation reuses one dated receipt per file" do
    get seo_workflows_path
    assert_select "#workflow-evidence a[href=?]", citation_csv_seo_workflows_path, text: "Import citation CSV"
    get setup_seo_workflows_path
    assert_select "#E3 a[href=?]", citation_csv_seo_workflows_path

    assert_no_difference -> { @site.source_snapshots.count } do
      preview
      assert_response :success
      assert_select "h2", text: "Directory check preview"
      assert_select "li[id=?]", "directory-shops.example", text: /Critical.*Duplicate listings.*Phone mismatch/m
      assert_select "li[id=?]", "directory-town.example", text: /Important.*Missing listing/m
      assert_select "li[id=?]", "directory-cycle.example", text: /Listing presence unverified/
      assert_select "a[href=?]", "https://shops.example/harbour-old"
      token = preview_token
      save(token, confirmed: "0")
      assert_redirected_to citation_csv_seo_workflows_path
    end

    receipt = import
    assert_equal "citation_audit", receipt.metrics["kind"]
    assert_equal "local-directories", receipt.metrics["comparison_scope"]
    assert_includes receipt.external_id, Digest::SHA256.file(fixture("baseline")).hexdigest
    assert_equal Date.new(2026, 11, 24), receipt.observed_on
    follow_redirect!
    assert_select "h1", text: "Citation CSV import"
    assert_select "a[href=?]", citation_checklist_seo_workflows_path

    assert_no_difference -> { @site.source_snapshots.count } do
      preview(day: "2026-11-25")
      assert_response :success
      assert_select "dd", text: "24 Nov 2026"
      save(preview_token)
      assert_redirected_to source_snapshot_path(receipt)
    end
    files = download_citation_notes
    title = "Searchdesk E3 Citation audit 2026-11-24 #{receipt.id}"
    assert_includes files.fetch("_index.md"), "[[#{title}]]"
    note = files.fetch("#{title}.md")
    ["Owner-confirmed citation CSV", "Duplicate listings, Phone mismatch", "cycle.example · Inconclusive",
      source_snapshot_path(receipt, anchor: "directory-shops.example")].each { |text| assert_includes note, text }
    assert_equal 1, files.keys.count { |name| name.start_with?("Searchdesk E3 Citation audit") }
  end

  test "a mismatched or mixed business export cannot be saved or bypass the preview through the old form" do
    original = File.read(fixture("baseline"))
    [
      original.sub("Harbour Bikes,", "Hill Bikes,"),
      original.sub("https://www.harbour-bikes.example", "https://hill-bikes.example")
    ].each do |csv|
      Tempfile.create(["mixed-citations", ".csv"]) do |file|
        file.write(csv)
        file.flush
        preview(file: file.path)
        assert_response :unprocessable_content
        assert_includes response.body, "business name and website must match the selected site on every row"
        assert_select "input[name=preview_token]", count: 0
      end
    end
    post import_evidence_seo_workflows_path, params: { observed_on: "2026-11-24", kind: "citation_audit",
      export: Rack::Test::UploadedFile.new(fixture("baseline"), "text/csv") }
    follow_redirect!
    assert_includes response.body, "Use Import citation CSV to preview"
    assert_empty @site.source_snapshots
  end

  test "other workspaces cannot preview the file or use its confirmation or receipt" do
    preview
    token = preview_token
    receipt = import
    other = site_for("Hill Bikes", @site.host)
    post select_site_path(other)
    preview
    assert_response :unprocessable_content
    assert_includes response.body, "business name and website must match"
    save(token)
    assert_redirected_to citation_csv_seo_workflows_path
    follow_redirect!
    assert_includes response.body, "preview expired or the selected workspace changed"
    get source_snapshot_path(receipt)
    assert_response :not_found
    assert_empty other.source_snapshots
  end

  test "inconclusive follow-ups leave marked and open E3 fixes pending in the checklist and vault" do
    baseline = import
    post mark_citation_fix_seo_workflows_path, params: { snapshot_id: baseline.id, directory: "shops.example", issue: "phone_mismatch" }
    assert_redirected_to citation_checklist_seo_workflows_path
    travel 1.day
    followup = import(name: "inconclusive", day: "2026-11-27")
    get citation_checklist_seo_workflows_path
    assert_select "li", text: /shops.example · Phone mismatch.*awaiting confirmation.*Inconclusive follow-up/m
    assert_select "li", text: /town.example · Missing listing.*Open.*Inconclusive follow-up/m
    assert_select "a[href=?]", source_snapshot_path(followup, anchor: "directory-shops.example")
    notes = download_citation_notes
    partial = notes.fetch("Searchdesk E3 Citation audit 2026-11-27 #{followup.id}.md")
    assert_includes partial, "shops.example · Partial coverage"
    assert_includes partial, "town.example · Inconclusive"
    tracker = notes.fetch("Searchdesk E3 Citation fix tracking.md")
    assert_includes tracker, "Fix marked · awaiting confirmation"
    assert_includes tracker, "Inconclusive follow-up"

    travel 1.day
    clear = import(name: "confirmation", day: "2026-11-28")
    get citation_checklist_seo_workflows_path
    assert_select "li", text: /shops.example · Phone mismatch.*Confirmed.*Confirming evidence/m
    assert_select "li", text: /town.example · Missing listing.*Open/m
    assert_select "a[href=?]", source_snapshot_path(clear, anchor: "directory-shops.example")
  end

  test "viewer and expired or modified previews cannot save evidence" do
    preview
    token = preview_token
    save("invalid-#{token}")
    assert_redirected_to citation_csv_seo_workflows_path
    travel 21.minutes
    save(token)
    assert_redirected_to citation_csv_seo_workflows_path

    viewer = User.create!(email: "citation-csv-viewer@example.test", password: "fixture-citation-password")
    @site.workspace.memberships.create!(user: viewer, role: "viewer")
    login(viewer)
    get citation_csv_seo_workflows_path
    assert_response :forbidden
    preview
    assert_response :forbidden
    save(token)
    assert_response :forbidden
    assert_empty @site.source_snapshots
  end

  private

  def site_for(name, host)
    workspace = Workspace.create!(name: "#{name} audit")
    workspace.memberships.create!(user: @owner, role: "owner")
    workspace.sites.create!(name: name, host: host, location: "Bath")
  end

  def login(user)
    post login_path, params: { session: { email: user.email, password: "fixture-citation-password" } }
  end

  def fixture(name)
    Rails.root.join("test/fixtures/files/citation_audit_#{name}.csv").to_s
  end

  def preview(file: fixture("baseline"), day: "2026-11-24")
    assert_no_enqueued_jobs do
      post preview_citation_csv_seo_workflows_path, params: { citation_export: Rack::Test::UploadedFile.new(file, "text/csv"),
        observed_on: day }
    end
  end

  def preview_token
    css_select("input[name=preview_token]").sole["value"]
  end

  def save(token, confirmed: "1")
    assert_no_enqueued_jobs do
      post save_citation_csv_seo_workflows_path, params: { preview_token: token, confirmed_export: confirmed }
    end
  end

  def import(name: "baseline", day: "2026-11-24")
    preview(file: fixture(name), day: day)
    assert_response :success
    assert_difference -> { @site.source_snapshots.count }, 1 do
      save(preview_token)
    end
    snapshot = @site.source_snapshots.order(:id).last
    assert_redirected_to source_snapshot_path(snapshot)
    snapshot
  end

  def download_citation_notes
    assert_no_enqueued_jobs { get download_brain_vault_seo_workflows_path }
    assert_response :success
    assert_equal "application/zip", response.media_type
    output, error, status = Open3.capture3("python3", "-c", <<~'PYTHON', stdin_data: response.body, binmode: true)
      import io, json, sys
      from pathlib import PurePosixPath
      from zipfile import ZipFile
      with ZipFile(io.BytesIO(sys.stdin.buffer.read())) as archive:
          print(json.dumps({PurePosixPath(name).name: archive.read(name).decode()
                            for name in archive.namelist() if "/wiki/citations/" in name}))
    PYTHON
    assert status.success?, error
    JSON.parse(output)
  end
end
