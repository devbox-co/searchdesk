require "test_helper"
require "open3"
require "tempfile"

class BrainSourceNotesTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    travel_to Time.utc(2026, 7, 1, 10)
    user = User.create!(email: "brain-source-fixture@example.test", password: "fixture-source-password")
    workspace = Workspace.create!(name: "Evidence fixture")
    workspace.memberships.create!(user: user, role: "owner")
    @site = workspace.sites.create!(name: "Fixture Heating", host: "evidence.example", location: "Bath")
    post login_path, params: { session: { email: user.email, password: "fixture-source-password" } }
  end

  test "saved receipts can create a validated vault on their own with dated notes and truthful coverage" do
    manual = import_manual
    ai = receipt(@site, SeoWorkflows::AiVisibilitySample::PROVIDER, "ai-fixture",
      "status" => "captured", "engine" => "gemini", "site_cited" => nil, "citation_count" => 0,
      "answer" => "PRIVATE_FIXTURE_ANSWER")
    pages = receipt(@site, SeoWorkflows::PageComparison::PROVIDER, "pages-fixture",
      "status" => "partial", "pages" => { "own" => { "render" => { "status" => "complete" } },
                                          "competitor" => { "render" => { "status" => "incomplete" } } })
    ads = receipt(@site, LocalSeoData::Collection::PROVIDER, "ads-fixture",
      "state" => "captured", "kind" => "dedicated_lsa", "coverage" => "no_ads_returned", "ad_rows" => 0)
    catalogue = receipt(@site, "gsc", "archive-fixture", "clicks" => 12)
    receipt(@site, "gsc", "daily-position-fixture", "source_basis" => "final_api", "clicks" => 999_933)
    old_host = receipt(@site, SeoWorkflows::PageComparison::PROVIDER, "stale-host",
      "host" => "old.example", "status" => "complete", "title" => "STALE_HOST_MARKER")
    pending = receipt(@site, SeoWorkflows::PageComparison::PROVIDER, "pending", "status" => "queued")
    other = Workspace.create!(name: "Same domain elsewhere").sites.create!(name: "Other site", host: @site.host, location: "York")
    foreign = receipt(other, SeoWorkflows::AiVisibilitySample::PROVIDER, "foreign", "status" => "captured", "citation_count" => 999_934)

    get seo_workflows_path
    assert_select "#workflow-evidence a[href=?]", download_brain_vault_seo_workflows_path
    entries = download_notes
    expected = {
      manual => ["Manual evidence", "Rows supplied · 2", "Coverage is limited to the supplied export"],
      ai => ["AI visibility sample", "Engine · Gemini", "No usable citation URLs returned"],
      pages => ["Rendered page comparison", "Only one page could be read", "Rendered checks complete for 1 of 2 pages"],
      ads => ["Local Services Ads sample", "Returned ads · 0", "The saved search returned no ads"],
      catalogue => ["Search Console import", "Clicks · 12", "Complete period coverage was not confirmed"]
    }
    expected.each do |snapshot, (label, fact, gap)|
      name = "Searchdesk #{label} 2026-07-01 #{snapshot.id}"
      note = entries.fetch("#{name}.md")
      assert_includes note, fact
      assert_includes note, gap
      assert_includes note, "#{source_snapshot_path(snapshot)})"
      assert_includes entries.fetch("_index.md"), "[[#{name}]]"
    end

    export = entries.to_json
    [old_host, pending, foreign].each do |snapshot|
      assert_not_includes export, "#{source_snapshot_path(snapshot)})"
    end
    assert_no_match(/PRIVATE_FIXTURE_ANSWER|STALE_HOST_MARKER|999933|999934/, export)
    assert_equal 5, entries.keys.count { |name| name.match?(/\ASearchdesk .+ 2026-07-01 \d+\.md\z/) }

    get source_snapshot_path(manual)
    assert_response :success
    assert_select "h1", text: "Manual evidence"
  end

  test "scheduled AI and competitor review receipts preserve known coverage gaps" do
    cycle = receipt(@site, SeoWorkflows::AiVisibilityCycle::PROVIDER, "cycle-fixture",
      "status" => "complete", "engines" => %w[gemini perplexity], "gaps" => { "perplexity" => "budget" })
    sample = receipt(@site, SeoWorkflows::AiVisibilitySample::PROVIDER, "linked-gemini-fixture",
      "status" => "captured", "engine" => "gemini", "cycle_id" => cycle.id, "site_cited" => true,
      "citation_count" => 2, "brand_mention" => { "status" => "mentioned" })
    cycle.update!(metrics: cycle.metrics.merge("samples" => { "gemini" => sample.id }))
    reviews = receipt(@site, SeoWorkflows::CompetitorReviews::PROVIDER, "reviews-fixture",
      "kind" => SeoWorkflows::CompetitorReviews::KIND, "state" => "captured", "reviews_sampled" => 2,
      "reviews_reported" => 10, "records" => [{ "complete_coverage" => true }, { "complete_coverage" => false }])

    entries = download_notes
    ai = entries.fetch("Searchdesk Scheduled AI visibility check 2026-07-01 #{cycle.id}.md")
    assert_includes ai, "Site link observed: yes across 2 usable citation URLs"
    assert_includes ai, "Perplexity · Scheduled citations · Coverage gap. DataForSEO task limit reached"
    assert_includes ai, "#{source_snapshot_path(cycle)})"
    note = entries.fetch("Searchdesk Competitor Google review sample 2026-07-01 #{reviews.id}.md")
    assert_includes note, "Reviews sampled · 2"
    assert_includes note, "Complete coverage was recorded for 1 of 5 reporting weeks"
  end

  test "a citation receipt uses the dedicated hub instead of a second source note" do
    audit = receipt(@site, SeoWorkflows::EvidenceImport::PROVIDER, "citation-fixture",
      "kind" => "citation_audit", "records" => [{ "directory" => "directory.example", "tier" => 1, "issues" => [] }])
    entries = download_notes
    assert entries.key?("Searchdesk E3 Citation audit 2026-07-01 #{audit.id}.md")
    assert_not entries.key?("Searchdesk Citation NAP audit 2026-07-01 #{audit.id}.md")
  end

  private

  def receipt(site, provider, id, metrics)
    site.source_snapshots.create!(provider: provider, external_id: id, title: "Fixture #{id}",
      scope: "Fictional evidence", observed_on: Date.current, metrics: { "host" => site.host }.merge(metrics))
  end

  def import_manual
    Tempfile.create(["manual-receipt", ".csv"]) do |file|
      file.write("check,result\nfirst,one\nsecond,two\n")
      file.rewind
      post import_evidence_seo_workflows_path, params: { kind: "manual", observed_on: Date.current.iso8601,
        export: Rack::Test::UploadedFile.new(file.path, "text/csv") }
    end
    @site.source_snapshots.find_by!(provider: SeoWorkflows::EvidenceImport::PROVIDER)
  end

  def download_notes
    assert_no_enqueued_jobs { get download_brain_vault_seo_workflows_path }
    assert_response :success
    assert_equal "application/zip", response.media_type
    output, error, success = Open3.capture3("python3", "-c", <<~'PYTHON', stdin_data: response.body, binmode: true)
      import io, json, sys
      from pathlib import PurePosixPath
      from zipfile import ZipFile
      with ZipFile(io.BytesIO(sys.stdin.buffer.read())) as archive:
          print(json.dumps({PurePosixPath(name).name: archive.read(name).decode()
                            for name in archive.namelist()
                            if "/wiki/sources/" in name or "/wiki/citations/Searchdesk " in name
                            or "/.raw/sources/searchdesk/" in name and name.endswith(".json")}))
    PYTHON
    assert success.success?, error
    JSON.parse(output)
  end
end
