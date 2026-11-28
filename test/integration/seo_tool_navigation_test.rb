require "test_helper"

class SeoToolNavigationTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @owner = User.create!(email: "tools-owner@example.test", password: "fixture-tools-password")
    @workspace = Workspace.create!(name: "SEO tools fixture")
    @membership = @workspace.memberships.create!(user: @owner, role: "owner")
    @site = @workspace.sites.create!(name: "Example heating", host: "heating.example", location: "Bath")
    post login_path, params: { session: { email: @owner.email, password: "fixture-tools-password" } }
  end

  test "the directory exposes every template, searches by intent and links to preselected evidence" do
    assert_no_enqueued_jobs do
      get seo_tools_path
      assert_response :success
      assert_select ".primary-nav a[aria-current=page][href=?]", seo_tools_path
      assert_select "form[role=search] label[for=q]", "Find an SEO tool"
      assert_select "nav[aria-label='Tool categories'] a[href='#visibility']"
      assert_select "#visibility[tabindex='-1']"
      assert_equal SeoWorkflows::Catalogue::TEMPLATES.keys.sort, css_select("[data-workflow]").map { |card| card["data-workflow"] }.sort
      assert_select "[data-workflow='E3'] a[href=?]", citation_checklist_seo_workflows_path
      assert_select "[data-workflow='P1'] a[href=?]", prospect_audits_path
      assert_select "[data-workflow='E1'] a[href=?]", seo_workflows_path(evidence: "post_brief", anchor: "workflow-evidence")
      get seo_tools_path, params: { q: "Google Maps grid" }
      assert_select "[data-workflow]", count: 1
      assert_select "[data-workflow='M1'] a[href=?]", visibility_maps_path
      get seo_tools_path, params: { q: "review replies" }
      assert_select "[data-workflow]", count: 1
      assert_select "[data-workflow='E2'] a[href=?]", local_reviews_path(anchor: "review-replies")
      get seo_tools_path, params: { q: "unmatched tool" }
      assert_select "[data-workflow]", count: 0
      assert_select "a[href=?]", seo_tools_path, text: "Clear search"
    end
  end

  test "context links open the exact saved report, draft and comparison for the selected site" do
    weekly = save_run("R1", status: "complete")
    monthly = save_run("R2", status: "awaiting_approval")
    expired = save_run("R4", status: "awaiting_approval")
    expired.update_columns(updated_at: Time.current - SeoWorkflowRun::REVIEW_WINDOW - 1.minute)
    other = Workspace.create!(name: "Another workspace").sites.create!(name: "Other heating", host: @site.host, location: "Bath")
    foreign = save_run("E1", status: "awaiting_approval", site: other)
    stale = save_run("E1", status: "awaiting_approval", host: "former-heating.example")
    sample = @site.source_snapshots.create!(provider: SeoWorkflows::PageComparison::PROVIDER, title: "Landing page comparison",
      external_id: "fixture-page-comparison", observed_on: Date.current, scope: "Saved public comparison",
      metrics: { "host" => @site.host, "status" => "queued" })

    get dashboard_path
    assert_select "main a[href=?]", seo_workflow_path(weekly), text: "Latest weekly performance report"
    assert_select "main a[href=?]", reports_path, text: "Reports"
    assert_select "#workflow-approvals a[href=?]", seo_workflow_path(monthly)
    assert_select "#workflow-approvals a[href=?]", actions_path(anchor: "workflow-approvals"), text: "View all approvals"
    [expired, foreign, stale].each do |run|
      assert_select "#workflow-approvals a[href=?]", seo_workflow_path(run), count: 0
    end
    assert_select "#maps-visibility a", text: "Maps scan tools" do |links|
      assert_equal visibility_maps_path(anchor: "maps-scan-settings"), links.sole["href"]
    end
    get reports_path
    assert_select "[data-workflow]", count: 4
    assert_select "[data-workflow='R1'] a[href=?]", seo_workflow_path(weekly)
    get site_audit_path
    assert_select "main a[href=?]", source_snapshot_path(sample), text: "View latest page comparison"
    assert_select "main a[href=?]", website_content_path(anchor: "page-comparison")
    get actions_path
    assert_select ".seo-pending-reviews a[href=?]", seo_workflow_path(monthly)
    [expired, foreign, stale].each do |run|
      assert_select ".seo-pending-reviews a[href=?]", seo_workflow_path(run), count: 0
    end

    @membership.update!(role: "viewer")
    get seo_tools_path
    assert_select "[data-workflow]", count: 15
    assert_select "[data-workflow='P1'] a[href=?]", prospect_audits_path, count: 0
    get actions_path
    assert_select ".seo-pending-reviews", count: 0
    get dashboard_path
    assert_select "#workflow-approvals", count: 0
    get reports_path
    assert_select "a[href=?]", brain_action_plan_seo_workflows_path, count: 0
    get seo_workflow_path(foreign)
    assert_response :not_found
  end

  test "a keyword links only to a competitor capture for the selected device" do
    market = "Bath, England, United Kingdom"
    @site.update!(location: market, tracking_mode: "dataforseo", rank_location_verified_at: Time.current,
      rank_location_name: market, rank_location_code: 123, rank_country_code: "GB")
    keyword = Tracking::Enrollment.call(site: @site, phrase: "heating repair", devices: %w[desktop mobile])
    series = keyword.tracking_series.find_by!(device: "desktop")
    pack = { "type" => "local_pack", "page" => 1, "position" => "left", "is_paid" => false,
      "rank_absolute" => 4, "cid" => "16745678901234567890", "title" => "Example Rival" }
    capture = Tracking::RecordResult.call(series: series, captured_at: Time.current, items: [pack])
    target = competitor_capture_seo_workflows_path(capture_id: capture.id)

    get keyword_path(keyword, device: "desktop")
    assert_select "a[href=?]", target, text: "View local competitors for this search"
    get target
    assert_response :success
    get keyword_path(keyword, device: "mobile")
    assert_select "a[href=?]", target, count: 0
  end

  test "subject pages use scoped saved reports and keep write controls owner-only" do
    review = save_run("M2", status: "complete")
    profile = save_run("M3", status: "complete")
    weekly = save_run("R1", status: "complete")
    other = Workspace.create!(name: "Unrelated workspace").sites.create!(name: "Unrelated heating", host: @site.host, location: "Bath")
    foreign = save_run("M2", site: other, status: "complete")
    stale = save_run("M2", host: "previous.example", status: "complete")
    assert_no_enqueued_jobs do
      get local_presence_path
      assert_select "main a[href=?]", local_reviews_path, text: "Review trends and replies"
      assert_select "main a[href=?]", local_reviews_path(anchor: "review-replies"), text: "Reply to reviews"
      assert_select "main a[href=?]", local_business_profile_path, text: "Open profile changes and posts"
      assert_select "main a[href=?]", local_business_profile_path(anchor: "profile-posts"), text: "Posts"
      get seo_tools_path
      assert_select "[data-workflow='M2'] a[href=?]", seo_workflow_path(review), text: "View saved result"
      [foreign, stale].each { |run| assert_select "[data-workflow='M2'] a[href=?]", seo_workflow_path(run), count: 0 }
      get local_reviews_path
      assert_select "main a[href=?]", seo_workflow_path(review), text: "View latest review report"
      [foreign, stale].each { |run| assert_select "main a[href=?]", seo_workflow_path(run), count: 0 }
      assert_select "nav[aria-label='Reviews on this page'] a[href='#review-replies']"
      assert_select "#review-replies[tabindex='-1']"
      assert_select "#review-trends details a[href=?]", seo_workflows_path(evidence: SeoWorkflows::TrustpilotReviews::KIND, import_for: "M2", anchor: "workflow-evidence")
      get local_business_profile_path
      assert_select "main a[href=?]", seo_workflow_path(profile), text: "View latest profile changes"
      get reports_path, params: { period: "weekly" }
      assert_select "nav[aria-label='Reporting periods'] a[aria-current='page']", "Weekly"
      assert_select "#report-history a[href=?]", seo_workflow_path(weekly)
      get reports_path, params: { period: "locations" }
      assert_select "p", /at least one other location/
      get reports_path, params: { period: "invalid" }
      assert_response :not_found
      get visibility_maps_path
      assert_select "nav[aria-label='Visibility sections'] a[aria-current='page']", "Google Maps"
      get visibility_ai_path
      assert_select "h1", "AI visibility"
      get visibility_local_services_ads_path
      assert_select "h1", "Local Services Ads"
      get visibility_competitors_path
      assert_select "main a[href=?]", competitor_ads_seo_workflows_path
      get website_content_path
      assert_select "form[action=?] input[name='return_to'][value='section']", compare_landing_pages_seo_workflows_path
      @membership.update!(role: "viewer")
      get website_content_path
      assert_select "form[action=?]", compare_landing_pages_seo_workflows_path, count: 0
      get local_reviews_path
      assert_select "#review-replies form", count: 0
      assert_select "main a[href=?]", seo_workflow_path(review)
      get reports_path, params: { period: "locations" }
      assert_select "main a[href=?]", seo_workflows_path(anchor: "workflow-location-rollup"), count: 0
    end
  end

  test "comparison errors return to the Website form for submissions from that section" do
    assert_no_enqueued_jobs do
      post compare_landing_pages_seo_workflows_path, params: { origin: "website",
        own_page_url: "https://different.example/page", competitor_page_url: "https://rival.example/page" }
      assert_redirected_to website_content_path(anchor: "page-comparison")
    end
  end

  test "canonical controls replace legacy forms and old anchors still resolve" do
    get seo_workflows_path
    assert_select "main a[href=?]", seo_tools_path, "All SEO tools"
    assert_select "#task-R1[tabindex='-1'] a[href=?]", reports_path(period: "weekly", anchor: "workflow-controls-R1")
    assert_select "form[action=?]", run_seo_workflows_path, count: 0
    assert_select "form[action=?]", schedule_seo_workflows_path, count: 0
    assert_select "#task-notifications"
    assert_select "#workflow-results"
    get setup_seo_workflows_path
    assert_select "#setup-local-presence #E2[tabindex='-1']"
    assert_select "#setup-reports #R3[tabindex='-1']"
    assert_select "#R1[tabindex='-1'] a[href=?]", reports_path(period: "weekly", anchor: "workflow-controls-R1")
    assert_select "#M1 #maps-scan-tools[href=?]", visibility_maps_path(anchor: "maps-scan-settings")
    assert_select "#M5 #m5-brand-mentions[href=?]", visibility_ai_path(anchor: "m5-brand-mentions")
    assert_select "#E4 #compare-competitor-pages[href=?]", website_content_path(anchor: "page-comparison")
    assert_select ".workflow-guide form", count: 0
    get seo_tools_path
    assert_select ".workspace-nav-primary a", count: 3
    assert_select "button[aria-controls='workspace-more-links'][aria-expanded='false'][hidden]"
    assert_select "#workspace-more-links a[aria-current='page'][href=?]", seo_tools_path

    post schedule_seo_workflows_path, params: { template: "R1", enabled: "1", return_to: "section" }
    assert_redirected_to reports_path(period: "weekly", anchor: "workflow-controls-R1")
    follow_redirect!
    assert_select "#workflow-controls-R1 input[name='mode'][value='saved']"
    assert_select "#workflow-controls-R1", /Schedule on for saved evidence/
    post schedule_seo_workflows_path, params: { template: "R1", enabled: "0", return_to: "https://outside.example" }
    assert_redirected_to seo_workflows_path

    patch maps_visibility_alerts_seo_workflows_path, params: { return_to: "section", rank_device: "desktop",
      map_scan: "stored-grid", site: { m1_solv_drop_threshold: "3", m1_rank_drop_threshold: "" } }
    assert_redirected_to visibility_maps_path(rank_device: "desktop", map_scan: "stored-grid", anchor: "maps-visibility-alerts")
    assert_equal 3, @site.reload.m1_solv_drop_threshold
    get local_reviews_path
    assert_select "#workflow-controls-M2 input[name='mode'][value='saved']"
    get seo_workflows_path, params: { evidence: "review_activity", import_for: "M2" }
    assert_select "#workflow-evidence[open] input[name='import_for'][value='M2']"
    get seo_workflows_path, params: { evidence: "review_activity", import_for: "E4" }
    assert_select "#workflow-evidence input[name='import_for']", count: 0
  end

  private

  def save_run(key, status:, site: @site, host: site.host)
    site.seo_workflow_runs.create!(template_key: key, site_host: host, period_on: Date.current - 1, status: status,
      result: [{ "text" => "Saved observation", "source" => "Fixture", "path" => source_snapshots_path }])
  end
end
