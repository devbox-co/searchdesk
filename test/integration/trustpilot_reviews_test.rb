require "test_helper"
require "tempfile"

class TrustpilotReviewsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  KIND = SeoWorkflows::TrustpilotReviews::KIND
  PROFILE = "https://www.trustpilot.com/review/heating.example"

  setup do
    travel_to Time.utc(2026, 6, 15, 12)
    @owner = User.create!(email: "trustpilot-owner@example.test", password: "fixture-trustpilot-password")
    @workspace = Workspace.create!(name: "Trustpilot fixture")
    @membership = @workspace.memberships.create!(user: @owner, role: "owner")
    @site = @workspace.sites.create!(name: "Fixture Heating", host: "heating.example", location: "Bath")
    post login_path, params: { session: { email: @owner.email, password: "fixture-trustpilot-password" } }
  end

  test "M2 imports a verified Trustpilot profile and shows separate weekly ratings and coverage with source links" do
    get setup_seo_workflows_path
    assert_select "#M2 a[href=?]", seo_workflows_path(evidence: KIND, anchor: "workflow-evidence")
    get seo_workflows_path(evidence: KIND)
    assert_select "#confirmed_profile[checked]", false

    import_rows("#{PROFILE},2026-06-07,3,4.33,complete\n")
    previous = @site.source_snapshots.sole
    current_rows = "https://uk.trustpilot.com/review/www.heating.example/,2026-06-14,5,4.8,complete\n#{PROFILE},2026-05-31,2,,partial\n"
    assert_no_enqueued_jobs { import_rows(current_rows) }
    latest = @site.source_snapshots.order(:id).last
    assert_redirected_to source_snapshot_path(latest)
    assert_equal PROFILE, latest.metrics["profile_url"]
    assert_equal [true, false], latest.metrics.fetch("records").pluck("complete_coverage")
    assert_no_enqueued_jobs { import_rows(current_rows) }
    assert_equal 2, @site.source_snapshots.count

    get source_snapshot_path(latest)
    assert_select "a[href=?]", PROFILE
    assert_select "tr", /2026-06-14.*5.*4\.8.*Complete/m
    assert_select "tr", /2026-05-31.*2.*Unavailable.*Partial/m

    assert_no_enqueued_jobs { get evidence_preview_seo_workflows_path(template: "M2") }
    assert_select "li", /Trustpilot.*5 new reviews.*rating 4\.8.*Complete coverage.*Previous week: 3 new reviews.*4\.33/m
    assert_select "a[href=?]", source_snapshot_path(latest)
    assert_select "a[href=?]", source_snapshot_path(previous)
    post run_seo_workflows_path, params: { template: "M2" }
    follow_redirect!
    assert_select "li", /Trustpilot.*Previous week: 3 new reviews/m
    run = @site.seo_workflow_runs.find_by!(template_key: "M2", period_on: Date.new(2026, 6, 14))
    assert_equal "complete", run.status

    import_rows("#{PROFILE},2026-06-14,2,4.0,partial\n")
    post run_seo_workflows_path, params: { template: "M2" }
    follow_redirect!
    assert_select "li", /2 new reviews.*Partial coverage.*Two complete weeks/m
    refute_match(/Previous week: 3 new reviews/, run.reload.result.to_json)

    travel 7.days
    get evidence_preview_seo_workflows_path(template: "M2")
    assert_select "li", /Trustpilot.*Coverage gap.*No weekly Trustpilot row/m
  end

  test "invalid listing, incomplete authorisation and invalid aggregates save no evidence" do
    valid = "#{PROFILE},2026-06-14,0,,complete\n"
    assert_no_enqueued_jobs { import_rows(valid, confirmed: "0") }
    assert_match(/Confirm that you may use/, flash[:alert])
    [PROFILE.sub("heating.example", "other.example"), PROFILE.sub("www.trustpilot.com", "trustpilot.com.example"),
      PROFILE + "?ref=tracking", PROFILE.sub("https:", "http:")].each do |link|
      import_rows("#{link},2026-06-14,2,4,complete\n")
      assert_match(/exact website domain/, flash[:alert])
    end
    ["#{PROFILE},2026-06-15,0,,complete\n", "#{PROFILE},2026-06-14,0,5,complete\n", valid + valid].each do |bad|
      import_rows(bad)
      assert_redirected_to seo_workflows_path(evidence: KIND, anchor: "workflow-evidence")
    end
    assert_empty @site.source_snapshots
    import_rows(valid)
    receipt = @site.source_snapshots.sole
    get evidence_preview_seo_workflows_path(template: "M2")
    assert_select "li", /0 new reviews.*rating unavailable.*Complete coverage/m

    @membership.update!(role: "viewer")
    import_rows(valid)
    assert_response :forbidden

    other = User.create!(email: "trustpilot-other@example.test", password: "fixture-trustpilot-password")
    other_workspace = Workspace.create!(name: "Another Trustpilot workspace")
    other_workspace.memberships.create!(user: other, role: "owner")
    other_site = other_workspace.sites.create!(name: "Another business", host: @site.host, location: "Bath")
    post login_path, params: { session: { email: other.email, password: "fixture-trustpilot-password" } }
    get source_snapshot_path(receipt)
    assert_response :not_found
    assert_empty other_site.source_snapshots
  end

  private

  def import_rows(rows, confirmed: "1")
    Tempfile.create(["weekly", ".csv"]) do |file|
      file.write("profile_url,week_ending,new_reviews,average_rating,coverage\n" + rows)
      file.flush
      post import_evidence_seo_workflows_path, params: { kind: KIND, confirmed_profile: confirmed, observed_on: Date.current.iso8601,
        export: Rack::Test::UploadedFile.new(file.path, "text/csv") }
    end
  end
end
