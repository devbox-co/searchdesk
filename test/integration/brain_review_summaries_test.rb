require "test_helper"
require "open3"
require "tempfile"

class BrainReviewSummariesTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    travel_to Time.utc(2026, 6, 15, 12)
    owner = User.create!(email: "brain-reviews@example.test", password: "fictional-brain-reviews-password")
    workspace = Workspace.create!(name: "Review vault fixture")
    workspace.memberships.create!(user: owner, role: "owner")
    @site = workspace.sites.create!(name: "Fixture Heating", host: "heating.example", location: "Bath")
    post login_path, params: { session: { email: owner.email, password: "fictional-brain-reviews-password" } }
  end

  test "a review-only vault includes weekly readings, links and gaps without reviewer data" do
    prior = google_receipt(@site, observed_on: "2026-06-08", period_on: "2026-06-07", scope: "current",
      weeks: [week("2026-05-24", 1, 4, true)])
    google_receipt(@site, observed_on: "2026-06-12", period_on: "2026-06-07", scope: "obsolete",
      weeks: [week("2026-05-17", 77, 1, true), week("2026-06-07", 71, 1, true)])
    current = google_receipt(@site, observed_on: "2026-06-15", period_on: "2026-06-14", scope: "current",
      weeks: [week("2026-06-14", 4, 4.25, true), week("2026-06-07", 0, nil, true), week("2026-05-31", 2, 3, false)])
    google_receipt(@site, observed_on: "2026-06-16", period_on: "2026-06-14", scope: "future",
      weeks: [week("2026-06-14", 79, 1, true)])
    other = Workspace.create!(name: "Other fixture").sites.create!(name: "Other business", host: @site.host, location: "Bath")
    foreign = google_receipt(other, observed_on: "2026-06-15", period_on: "2026-06-14", scope: "current",
      weeks: [week("2026-06-14", 78, 1, true)])

    trustpilot = import_trustpilot(<<~CSV)
      profile_url,week_ending,new_reviews,average_rating,coverage
      https://www.trustpilot.com/review/heating.example,2026-06-14,5,4.8,complete
      https://www.trustpilot.com/review/heating.example,2026-05-31,2,,partial
    CSV
    damaged = trustpilot.metrics.deep_dup
    damaged.fetch("records").first.merge!("reviewer_name" => "Private Fixture Name", "text" => "Private fixture review")
    trustpilot.update!(metrics: damaged)
    @site.seo_workflow_runs.create!(template_key: "E2", site_host: @site.host, status: "approved", period_on: Date.current,
      result: [{ "source" => "Review reply", "text" => "Private fixture reply" }])

    get seo_workflows_path
    assert_select "#workflow-evidence a[href=?]", download_brain_vault_seo_workflows_path
    assert_no_enqueued_jobs { get download_brain_vault_seo_workflows_path }
    assert_response :success
    assert_equal "application/zip", response.media_type
    entries = review_entries
    google = entries.fetch("Searchdesk M2 Google reviews 2026-06-14.md")
    trustpilot_note = entries.fetch("Searchdesk M2 Trustpilot reviews 2026-06-14.md")
    assert_includes google, "| 2026-06-14 | 4 | 4.25 / 5 | Complete |"
    assert_includes google, "| 2026-06-07 | 0 | Unavailable | Complete |"
    assert_includes google, "| 2026-05-31 | 2 | 3 / 5 | Partial sample |"
    assert_includes google, "| 2026-05-24 | 1 | 4 / 5 | Complete |"
    assert_includes google, "| 2026-05-17 | Unavailable | Unavailable | Coverage gap | No saved reading |"
    assert_includes google, "#{source_snapshot_path(prior)})"
    assert_includes google, "#{source_snapshot_path(current)})"
    assert_includes trustpilot_note, "| 2026-06-14 | 5 | 4.8 / 5 | Complete |"
    assert_includes trustpilot_note, "| 2026-06-07 | Unavailable | Unavailable | Coverage gap | No saved reading |"
    assert_includes trustpilot_note, "| 2026-05-31 | 2 | Unavailable | Partial sample |"
    assert_includes trustpilot_note, "#{source_snapshot_path(trustpilot)})"
    assert_includes entries.fetch("_index.md"), "[[Searchdesk M2 Google reviews 2026-06-14]]"
    assert_includes entries.fetch("_index.md"), "[[Searchdesk M2 Trustpilot reviews 2026-06-14]]"
    assert_not_includes entries.to_json, source_snapshot_path(foreign)
    refute_match(/Private Fixture Name|Private fixture review|Private fixture reply|reviewer_name|review_text/, entries.to_json)
  end

  test "a Trustpilot-only vault marks Google coverage missing across all five weeks" do
    receipt = import_trustpilot(<<~CSV)
      profile_url,week_ending,new_reviews,average_rating,coverage
      https://www.trustpilot.com/review/heating.example,2026-06-14,0,,complete
    CSV

    assert_no_enqueued_jobs { get download_brain_vault_seo_workflows_path }
    assert_response :success
    entries = review_entries
    google = entries.fetch("Searchdesk M2 Google reviews 2026-06-14.md")
    trustpilot = entries.fetch("Searchdesk M2 Trustpilot reviews 2026-06-14.md")
    assert_equal 5, google.scan("| Coverage gap | No saved reading |").size
    assert_includes trustpilot, "| 2026-06-14 | 0 | Unavailable | Complete |"
    assert_includes trustpilot, "#{source_snapshot_path(receipt)})"
  end

  private

  def week(date, count, rating, complete)
    { "week_ending" => date, "new_reviews" => count, "average_rating" => rating, "complete_coverage" => complete,
      "reviewer_name" => "Private Fixture Name", "review_text" => "Private fixture review" }
  end

  def google_receipt(site, observed_on:, period_on:, scope:, weeks:)
    site.source_snapshots.create!(provider: LocalSeoData::DataForSeoCollection::PROVIDER, external_id: "fixture-#{observed_on}-#{scope}",
      title: "Fictional Google review sample", observed_on: observed_on, scope: "Fictional Google review sample",
      metrics: { "host" => site.host, "kind" => "review_activity", "state" => "captured", "scope_digest" => scope,
                 "period_on" => period_on, "records" => weeks })
  end

  def import_trustpilot(csv)
    Tempfile.create(["trustpilot", ".csv"]) do |file|
      file.write(csv)
      file.flush
      post import_evidence_seo_workflows_path, params: { kind: SeoWorkflows::TrustpilotReviews::KIND, confirmed_profile: "1",
        observed_on: Date.current.iso8601, export: Rack::Test::UploadedFile.new(file.path, "text/csv") }
    end
    @site.source_snapshots.find_by!(provider: SeoWorkflows::EvidenceImport::PROVIDER)
  end

  def review_entries
    output, error, status = Open3.capture3("python3", "-c", <<~'PYTHON', stdin_data: response.body, binmode: true)
      import io, json, sys
      from pathlib import PurePosixPath
      from zipfile import ZipFile
      with ZipFile(io.BytesIO(sys.stdin.buffer.read())) as vault:
          print(json.dumps({PurePosixPath(name).name: vault.read(name).decode()
                            for name in vault.namelist()
                            if "/wiki/reviews/" in name or ("/.raw/sources/searchdesk/" in name and name.endswith(".json"))}))
    PYTHON
    assert status.success?, error
    JSON.parse(output)
  end
end
