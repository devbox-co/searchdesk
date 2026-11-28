require "test_helper"
require "active_support/testing/constant_stubbing"

class CompetitorReviewsTest < ActionDispatch::IntegrationTest
  include ActiveSupport::Testing::ConstantStubbing
  include ActiveJob::TestHelper

  CID = "16745678901234567890"
  TASK_ID = "09041216-1444-0612-0000-7eaf4493f783"
  REVIEWS = SeoWorkflows::CompetitorReviews

  setup do
    travel_to Time.utc(2026, 6, 29, 12)
    @owner = User.create!(email: "competitor-reviews@example.test", password: "fixture-competitor-password")
    workspace = Workspace.create!(name: "Competitor reviews fixture")
    @membership = workspace.memberships.create!(user: @owner, role: "owner")
    @site = workspace.sites.create!(name: "Fixture Heating", host: "heating.example", location: "Bath, England, United Kingdom",
      tracking_mode: "dataforseo", rank_location_verified_at: Time.current, rank_location_name: "Bath, England, United Kingdom",
      rank_location_code: 123, rank_country_code: "GB")
    @series = Tracking::Enrollment.call(site: @site, phrase: "heating repair", devices: ["desktop"]).tracking_series.sole
    organic = { "type" => "organic", "rank_group" => 1, "rank_absolute" => 8, "url" => "https://heating.example/service" }
    pack = { "type" => "local_pack", "page" => 1, "position" => "left", "is_paid" => false, "rank_absolute" => 4,
      "cid" => CID, "title" => "Fixture Rival" }
    @capture = Tracking::RecordResult.call(series: @series, captured_at: Time.current, items: [organic, pack])
    @calls = []
    @provider_status = :ready
    post login_path, params: { session: { email: @owner.email, password: "fixture-competitor-password" } }
  end

  test "P2 requires exact paid approval and shows review activity in its report" do
    with_provider do
      get setup_seo_workflows_path
      assert_select "#P2 a[href=?]", competitor_reviews_seo_workflows_path
      get competitor_reviews_seo_workflows_path
      assert_select "a[href=?]", competitor_capture_seo_workflows_path(capture_id: @capture.id)
      get competitor_capture_seo_workflows_path(capture_id: @capture.id)
      assert_select "button", "Preview review sample for Fixture Rival"
      assert_select "#approve-competitor-reviews", false

      assert_no_enqueued_jobs(only: SeoCompetitorReviewsJob) { post preview_path, params: { cid: CID } }
      assert_select "#review-sample dd", CID
      assert_select "#review-sample p", /10 billable pages/
      assert_select "#approve-competitor-reviews[checked]", false
      token = css_select("input[name='approval_token']").sole["value"]
      assert_no_enqueued_jobs(only: SeoCompetitorReviewsJob) { approve(token, approved: "0") }
      assert_no_enqueued_jobs(only: SeoCompetitorReviewsJob) { approve(token + "wrong") }
      assert_empty REVIEWS.scope(@site)
      assert_empty @calls

      assert_enqueued_jobs(1, only: SeoCompetitorReviewsJob) { approve(token) }
      receipt = REVIEWS.scope(@site).sole
      assert_redirected_to source_snapshot_path(receipt)
      assert_no_enqueued_jobs(only: SeoCompetitorReviewsJob) { approve(token) }
      assert Tracking::DataForSeoBudget.daily_full?(Time.current)
      post preview_path, params: { cid: CID }
      assert_select "#review-sample [role=status]", /already has a reserved review sample/
      assert_select "#approve-competitor-reviews", false

      SeoCompetitorReviewsJob.perform_now(receipt.id)
      assert_equal "submitted", receipt.reload.metrics["state"]
      @provider_status = :processing
      SeoWorkflowScheduleJob.perform_now
      assert_equal "submitted", receipt.reload.metrics["state"]
      @provider_status = :ready
      SeoWorkflowScheduleJob.perform_now
      SeoCompetitorReviewsJob.perform_now(receipt.id)
      assert_equal %i[post get get], @calls.map(&:first)
      assert_equal "captured", receipt.reload.metrics["state"]
      refute_match(/Private fixture|fixture-review|owner_answer|review_sentiment|task_id/, receipt.metrics.to_json)
      get source_snapshot_path(receipt)
      assert_select "p", /1 → 2 new reviews.*Average rating 3\.0 → 4\.5/
      assert_select "a[href=?]", competitor_capture_seo_workflows_path(capture_id: @capture.id)
      get evidence_preview_seo_workflows_path(template: "P2")
      assert_select "li", /Fixture Rival.*1 → 2 new reviews/m
      assert_select "a[href=?]", source_snapshot_path(receipt)

      other = User.create!(email: "other-competitor-reviews@example.test", password: "fixture-competitor-password")
      unrelated = Workspace.create!(name: "Unrelated review workspace")
      unrelated.sites.create!(name: "Other", host: "other.example", location: "Bath")
      unrelated.memberships.create!(user: other, role: "owner")
      post login_path, params: { session: { email: other.email, password: "fixture-competitor-password" } }
      get source_snapshot_path(receipt)
      assert_response :not_found
      post preview_path, params: { cid: CID }
      assert_response :not_found
    end
  end

  test "P2 rejects an out-of-scope CID and preserves incomplete periods and mismatched provider results" do
    with_provider do
      post preview_path, params: { cid: "999" }
      assert_redirected_to competitor_capture_seo_workflows_path(capture_id: @capture.id)
      assert_empty REVIEWS.scope(@site)

      @provider_status = :partial
      approve(preview_token)
      receipt = REVIEWS.scope(@site).sole
      SeoCompetitorReviewsJob.perform_now(receipt.id)
      SeoCompetitorReviewsJob.perform_now(receipt.id)
      assert_equal "captured", receipt.reload.metrics["state"]
      get source_snapshot_path(receipt)
      assert_select "td", "Partial"
      assert_select "p", "Two complete weeks are needed to compare review activity."

      travel 7.days
      @provider_status = :wrong_cid
      approve(preview_token)
      different = REVIEWS.scope(@site).where.not(id: receipt.id).sole
      3.times { SeoCompetitorReviewsJob.perform_now(different.id) }
      assert_equal "unconfirmed", different.reload.metrics["state"]
      assert_nil REVIEWS.comparison(different)
      assert_equal 2, @calls.count { |verb, _| verb == :post }
    end
  end

  test "changing the owner's role after approval cancels collection before spending" do
    with_provider do
      approve(preview_token)
      receipt = REVIEWS.scope(@site).sole
      @membership.update!(role: "viewer")
      SeoCompetitorReviewsJob.perform_now(receipt.id)
      assert_equal "cancelled", receipt.reload.metrics["state"]
      assert_empty @calls
      post preview_path, params: { cid: CID }
      assert_response :forbidden
    end
  end

  private

  def preview_path = preview_competitor_reviews_seo_workflows_path(capture_id: @capture.id)

  def preview_token
    post preview_path, params: { cid: CID }
    assert_response :success
    css_select("input[name='approval_token']").sole["value"]
  end

  def approve(token, approved: "1")
    post request_competitor_reviews_seo_workflows_path(capture_id: @capture.id), params: { approval_token: token, approved: approved }
  end

  def with_provider
    values = { "DATAFORSEO_ENABLED" => "true", "DATAFORSEO_LOGIN" => "fixture", "DATAFORSEO_PASSWORD" => "fixture",
      "DATAFORSEO_M2_SITE_ID" => @site.id.to_s, "DATAFORSEO_M2_SITE_HOST" => @site.host, "DATAFORSEO_M2_PLACE_ID" => "ChIJourFixturePlace",
      "DATAFORSEO_M2_LOCATION_CODE" => "123", "DATAFORSEO_DAILY_TASK_LIMIT" => "1", "DATAFORSEO_31_DAY_TASK_LIMIT" => "10" }
    previous = ENV.to_h.slice(*values.keys)
    ENV.update(values)
    responder = method(:provider_response)
    client = Class.new(Tracking::DataForSeo) do
      define_method(:request) { |verb, path, body = nil, **| responder.call(verb, path, body) }
    end
    stub_const(Tracking, :DataForSeo, client) { yield }
  ensure
    values.each_key { |key| ENV[key] = previous[key] }
  end

  def provider_response(verb, path, body)
    @calls << [verb, path]
    if verb == :post
      assert_equal "/v3/business_data/google/reviews/task_post", path
      @posted = body.sole.stringify_keys
      assert_equal [CID, 123, "en", 100, "newest", 1], @posted.values_at("cid", "location_code", "language_code", "depth", "sort_by", "priority")
      assert_match(/\Asearchdesk-p2-\d+\z/, @posted.fetch("tag"))
      return { "tasks" => [{ "id" => TASK_ID, "status_code" => 20100 }] }
    end
    assert_equal "/v3/business_data/google/reviews/task_get/#{TASK_ID}", path
    return { "tasks" => [{ "id" => TASK_ID, "status_code" => 40602 }] } if @provider_status == :processing

    items = [review("2026-06-24", 5), review("2026-06-23", 4), review("2026-06-15", 3)]
    result = { "type" => "google_reviews", "cid" => @provider_status == :wrong_cid ? "999" : CID, "place_id" => "ChIJrivalFixturePlace",
      "location_code" => 123, "language_code" => "en", "reviews_count" => @provider_status == :partial ? 150 : 3, "items_count" => 3, "items" => items }
    { "tasks" => [{ "id" => TASK_ID, "status_code" => 20000, "data" => @posted, "result" => [result] }] }
  end

  def review(day, rating)
    { "type" => "google_reviews_search", "review_id" => "fixture-review-#{day}", "timestamp" => "#{day} 10:00:00 +00:00",
      "rating" => { "rating_type" => "Max5", "value" => rating }, "review_text" => "Private fixture text", "owner_answer" => "Private fixture reply" }
  end
end
