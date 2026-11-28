require "test_helper"
require "active_support/testing/constant_stubbing"

class CompetitorSearchAdsTest < ActionDispatch::IntegrationTest
  include ActiveSupport::Testing::ConstantStubbing
  include ActiveJob::TestHelper

  CAPTURE = Tracking::GoogleSearchAds
  BOARD = SeoWorkflows::CompetitorSearchAds
  TASK = "09041216-1444-0612-0000-7eaf4493f783"
  CID = "123456789"
  HOST = "rival.example"

  setup do
    travel_to Time.utc(2026, 6, 22, 12)
    @owner = User.create!(email: "p2-ads@example.test", password: "fictional-p2-ads-password")
    workspace = Workspace.create!(name: "P2 Search ads fixture")
    @membership = workspace.memberships.create!(user: @owner, role: "owner")
    @site = workspace.sites.create!(name: "Fixture Heating", host: "heating.example", location: "Bath", tracking_mode: "dataforseo",
      rank_location_verified_at: Time.current, rank_location_name: "Bath", rank_location_code: 123, rank_country_code: "GB")
    @series = Tracking::Enrollment.call(site: @site, phrase: "heating repair", devices: %w[desktop]).tracking_series.sole
    @legacy = record([organic, pack], metadata: {}, reference: TASK)
    @legacy.daily_slot.update!(task_id: TASK, attempted_at: Time.current, attempt_key: "scope-fixture")
    post login_path, params: { session: { email: @owner.email, password: "fictional-p2-ads-password" } }
  end

  test "P2 shows proven Search ad appearances, covered nonmatches and incomplete captures with scoped evidence" do
    get setup_seo_workflows_path
    assert_select "#P2 a[href=?]", competitor_ads_seo_workflows_path
    get competitor_ads_seo_workflows_path
    assert_select "a[href=?]", competitor_ad_capture_seo_workflows_path(capture_id: @legacy.id)
    assert_no_enqueued_jobs { save_target(confirmed: "0") }
    assert_nil BOARD.targets(@site.reload).first
    assert_no_enqueued_jobs { save_target(domain: "https://rival.example/path") }
    assert_nil BOARD.targets(@site.reload).first
    assert_no_enqueued_jobs { save_target }
    assert_equal ["Fixture Rival", HOST], BOARD.targets(@site.reload).first.values_at("name", "host")

    travel 1.day
    observed = record([organic, ad("www.#{HOST}", "https://www.#{HOST}/private-path?gclid=private-fixture", 1),
      ad("unrelated.example", "https://different.example/", 3)])
    assert_equal :observed, BOARD.status(observed, BOARD.targets(@site).first)
    assert_equal "partial", observed.evidence.dig(CAPTURE::KEY, "coverage")
    refute_match(/private-path|gclid|private-fixture|different\.example/, observed.evidence.to_json)
    travel 1.day
    absent = record([organic, ad("other.example", nil, 1), ad("lookalike.#{HOST}", nil, 3), pack(paid: true),
      ad(HOST, "https://#{HOST}/later", 50, page: 2)], pages: 2)
    assert_equal :not_observed, BOARD.status(absent, BOARD.targets(@site).first)
    travel 1.day
    incomplete = record([organic], metadata: { CAPTURE::RECEIPT_KEY => { "pages_count" => 1, "items_count" => 2, "item_types" => %w[organic paid] } })
    assert_equal :gap, BOARD.status(incomplete, BOARD.targets(@site).first)

    get competitor_ads_seo_workflows_path
    assert_select "li", /Observed at result position 1.*Some ad rows/m
    assert_select "li", /No matching Search ad in this capture/
    assert_select "li", /No saved Search ad data/
    assert_select "li", /Search ad coverage is incomplete/
    get evidence_preview_seo_workflows_path(template: "P2")
    assert_select "li", /1 observed, 1 no matching Search ad, 2 coverage gaps/
    assert_select "a[href=?]", competitor_ad_capture_seo_workflows_path(capture_id: observed.id)
    get competitor_ad_capture_seo_workflows_path(capture_id: observed.id)
    assert_select "li", "rival.example · Result position 1"

    patch save_competitor_ads_target_seo_workflows_path, params: { name: "Second Rival", domain: "other.example",
      site_id: @site.id, confirmed: "1" }
    assert_equal [HOST, "other.example"], BOARD.targets(@site.reload).pluck("host")
    get competitor_ads_seo_workflows_path
    assert_select "strong", "Second Rival"

    other = User.create!(email: "other-p2-ads@example.test", password: "fictional-p2-ads-password")
    other_workspace = Workspace.create!(name: "Another P2 workspace")
    other_workspace.sites.create!(name: "Other", host: "other.example", location: "Bath")
    other_workspace.memberships.create!(user: other, role: "owner")
    post login_path, params: { session: { email: other.email, password: "fictional-p2-ads-password" } }
    get competitor_ad_capture_seo_workflows_path(capture_id: observed.id)
    assert_response :not_found
    save_target
    assert_response :not_found
  end

  test "recovery matches the original receipt and only gets the existing provider task once" do
    responses = []
    legacy = @legacy
    settings = legacy.tracking_series.settings
    items = [organic, ad(HOST, "https://www.google.com/aclk?secret=fixture", 2), pack]
    responder = Class.new(Tracking::DataForSeo) do
      define_method(:request) do |verb, path, **|
        responses << [verb, path]
        { "tasks" => [{ "id" => TASK, "status_code" => 20000,
          "data" => settings.slice("device", "os").merge("se" => "google", "se_type" => "organic", "tag" => "scope-fixture"),
          "result" => [{ "datetime" => legacy.captured_at.iso8601, "keyword" => settings.fetch("keyword"),
            "location_code" => settings.fetch("location_code"), "language_code" => settings.fetch("language"),
            "items" => items, "pages_count" => 1, "items_count" => items.size, "item_types" => %w[organic paid local_pack] }] }] }
      end
    end
    environment = { "DATAFORSEO_ENABLED" => "true", "DATAFORSEO_LOGIN" => "fixture", "DATAFORSEO_PASSWORD" => "fixture",
      "DATAFORSEO_ALLOWED_SERIES_IDS" => @series.id.to_s }
    previous = ENV.to_h.slice(*environment.keys)
    ENV.update(environment)
    stub_const(Tracking, :DataForSeo, responder) do
      assert_enqueued_jobs(1, only: SeoCompetitorEvidenceJob) do
        post recover_competitor_ads_seo_workflows_path, params: { series_id: @series.id }
      end
      2.times { SeoCompetitorEvidenceJob.perform_now(@site.id, @series.id, @owner.id, "P2_ADS") }
      assert_equal [[:get, "/v3/serp/google/organic/task_get/advanced/#{TASK}"]], responses
      assert_equal({ "coverage" => "complete", "paid_rows" => 1, "ads" => [{ "host" => HOST, "position" => 2 }] },
        @legacy.reload.evidence.fetch(CAPTURE::KEY))
      assert_equal TASK, @legacy.evidence.fetch("reference")
      assert_equal "Fixture Rival", @legacy.evidence.fetch(Tracking::GoogleLocalPack::KEY).fetch("listings").sole.fetch("name")
      @membership.update!(role: "viewer")
      post recover_competitor_ads_seo_workflows_path, params: { series_id: @series.id }
      assert_response :forbidden
      save_target
      assert_response :forbidden
    end
  ensure
    environment&.each_key { |key| ENV[key] = previous[key] }
  end

  private

  def save_target(confirmed: "1", domain: HOST)
    patch save_competitor_ads_target_seo_workflows_path, params: { capture_id: @legacy.id, cid: CID, domain: domain, confirmed: confirmed }
  end

  def record(items, pages: 1, metadata: nil, reference: nil)
    metadata ||= { CAPTURE::RECEIPT_KEY => { "pages_count" => pages, "items_count" => items.size, "item_types" => items.pluck("type").uniq } }
    Tracking::RecordResult.call(series: @series, captured_at: Time.current, items: items, reference: reference, metadata: metadata)
  end

  def organic = { "type" => "organic", "page" => 1, "rank_group" => 1, "rank_absolute" => 5, "url" => "https://heating.example/service" }

  def pack(paid: false)
    { "type" => "local_pack", "page" => 1, "position" => "left", "is_paid" => paid,
      "rank_absolute" => 4, "cid" => CID, "title" => "Fixture Rival", "url" => "https://#{HOST}/" }
  end

  def ad(host, url, position, page: 1)
    { "type" => "paid", "page" => page, "domain" => host, "url" => url, "rank_absolute" => position }
  end
end
