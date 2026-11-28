require "test_helper"
require "active_support/testing/constant_stubbing"

class ProspectAiVisibilityTest < ActionDispatch::IntegrationTest
  include ActiveSupport::Testing::ConstantStubbing
  include ActiveJob::TestHelper

  QUESTION = "Where can I find a garden designer in Bath?"
  SAMPLE = SeoWorkflows::AiVisibilitySample
  PROSPECT = SeoWorkflows::ProspectAiVisibility
  REGIONAL_SCOPE = { rank_country_code: "GB", rank_location_name: "Bath, England, United Kingdom",
    rank_location_code: 123 }.freeze

  setup do
    @owner = User.create!(email: "prospect-ai@example.test", password: "fixture-prospect-ai")
    workspace = Workspace.create!(name: "P1 AI fixture")
    @membership = workspace.memberships.create!(user: @owner, role: "owner")
    @site = workspace.sites.create!(name: "Fixture Agency", host: "agency.example", location: "Bath", rank_location_verified_at: Time.current, **REGIONAL_SCOPE)
    @audit = audit_for("garden.example")
    @calls = []
    post login_path, params: { session: { email: @owner.email, password: "fixture-prospect-ai" } }
  end

  test "approval gates one request per engine and identifies prospect citations with the existing M5 collectors" do
    with_provider do
      get prospect_audit_path(@audit)
      assert_select "#ai-visibility select option", count: 4
      assert_select "#approve-prospect-ai", false

      SAMPLE::CORE_ENGINES.each do |engine|
        google = engine == SAMPLE::GOOGLE
        token = preview(engine)
        assert_select "#ai-visibility dd", google ? QUESTION : "Market: GB. #{QUESTION}"
        assert_select "#ai-visibility dd", "garden.example"
        assert_select "#ai-visibility dd", /Bath.*Desktop/ if google
        assert_select "#approve-prospect-ai[checked]", false
        before = @calls.size
        assert_no_enqueued_jobs(only: SeoAiVisibilitySampleJob) { approve(token, approved: "0") }
        assert_no_enqueued_jobs(only: SeoAiVisibilitySampleJob) { approve(token + "bad") }
        assert_equal before, @calls.size

        assert_enqueued_jobs(1, only: SeoAiVisibilitySampleJob) { approve(token) }
        assert_no_enqueued_jobs(only: SeoAiVisibilitySampleJob) { approve(token) }
        receipt = PROSPECT.new(@audit).samples.find_by!("metrics->>'engine' = ?", engine)
        assert_equal ["queued", "garden.example"], receipt.metrics.values_at("status", "citation_host")
        2.times { SeoAiVisibilitySampleJob.perform_now(receipt.id, @owner.id) }
        assert_equal before + 1, @calls.size
        assert_equal "captured", receipt.reload.metrics["status"]
        expected = { SAMPLE::GOOGLE => true, "gemini" => false, "perplexity" => nil, "chatgpt" => true }
        assert_equal expected[engine], receipt.metrics["site_cited"] unless engine == "perplexity"
        assert_nil receipt.metrics["site_cited"] if engine == "perplexity"
        refute_includes receipt.metrics.to_json, QUESTION
        refute_match(/private fixture answer|target-page/, receipt.metrics.to_json)
      end

      get prospect_audit_path(@audit)
      assert_select "#ai-visibility li", count: 4
      assert_select "#ai-visibility p", text: /Site link observed: yes/, count: 2
      assert_select "#ai-visibility p", /No usable citation URLs/
      assert_empty SourceSnapshot.visible_for(@site)
      assert Tracking::DataForSeoBudget.daily_full?(Time.current)
      assert_raises(SAMPLE::AlreadyReserved) do
        SAMPLE.call(site: @site, owner_id: @owner.id, engine: "chatgpt", country: "GB", prompt: QUESTION)
      end
      other_owner = User.create!(email: "other-ai@example.test", password: "fixture-prospect-ai")
      other_workspace = Workspace.create!(name: "Unrelated AI workspace")
      other_workspace.sites.create!(name: "Other site", host: "other.example", location: "Bath")
      other_workspace.memberships.create!(user: other_owner, role: "owner")
      post login_path, params: { session: { email: other_owner.email, password: "fixture-prospect-ai" } }
      get prospect_audit_path(@audit)
      assert_response :not_found
      post login_path, params: { session: { email: @owner.email, password: "fixture-prospect-ai" } }
      @membership.update!(role: "viewer")
      get prospect_audit_path(@audit)
      assert_response :forbidden
    end
  end

  test "same-site exact M5 evidence is reused for free while another hostname receives a fresh preview" do
    with_provider do
      original = @site.source_snapshots.create!(provider: SAMPLE::PROVIDER, external_id: "m5-saved-fixture",
        title: "ChatGPT response sample", scope: "Saved fictional citation sample.", observed_on: Date.current - 1,
        metrics: { "host" => @site.host, "status" => "captured", "engine" => "chatgpt", "model" => "gpt-4.1-mini-2025-04-14",
          "country" => "GB", "prompt_digest" => Digest::SHA256.hexdigest(QUESTION), "site_cited" => true, "citation_count" => 2 })
      assert preview("chatgpt")
      same_site = audit_for(@site.host)
      assert_no_enqueued_jobs(only: SeoAiVisibilitySampleJob) do
        post preview_ai_visibility_prospect_audit_path(same_site), params: { engine: "chatgpt", question: QUESTION }
      end
      follow_redirect!
      receipt = PROSPECT.new(same_site).samples.sole
      assert_equal original.id, receipt.metrics["reused_snapshot_id"]
      assert_select "#ai-visibility a[href=?]", source_snapshot_path(original)
      assert_select "#approve-prospect-ai", false
      assert_equal [original.id], SourceSnapshot.visible_for(@site).pluck(:id)
      assert_empty @calls
      ENV["DATAFORSEO_DAILY_TASK_LIMIT"] = "2"
      refute Tracking::DataForSeoBudget.daily_full?(Time.current)
    end
  end

  test "changed permissions and Google markets cancel queued samples before any provider request" do
    with_provider do
      token = preview(SAMPLE::GOOGLE)
      @site.update!(rank_location_code: 456)
      assert_no_enqueued_jobs(only: SeoAiVisibilitySampleJob) { approve(token) }
      approve(preview(SAMPLE::GOOGLE))
      receipt = PROSPECT.new(@audit).samples.sole
      @membership.update!(role: "viewer")
      SeoAiVisibilitySampleJob.perform_now(receipt.id, @owner.id)
      assert_equal "cancelled", receipt.reload.metrics["status"]
      @membership.update!(role: "owner")
      other_audit = audit_for("another.example")
      post preview_ai_visibility_prospect_audit_path(other_audit), params: { engine: SAMPLE::GOOGLE, question: QUESTION }
      assert_select "#ai-visibility [role=status]", SAMPLE::DAILY_RESERVATION_MESSAGE
      assert_select "#approve-prospect-ai", false
      assert_empty @calls
    end
  end

  private

  def audit_for(host)
    @site.prospect_audits.create!(site_host: @site.host, target_host: host, market: "Bath", business_name: "Garden Studio",
      keyword: "garden design", requested_on: Date.current, requested_by: @owner, website_status: "complete")
  end

  def preview(engine)
    post preview_ai_visibility_prospect_audit_path(@audit), params: { engine: engine, question: QUESTION }
    assert_response :success
    assert_select "#ai-visibility strong", "One billable DataForSEO task"
    css_select("#ai-visibility input[name='approval_token']").sole["value"]
  end

  def approve(token, approved: "1")
    post request_ai_visibility_prospect_audit_path(@audit), params: { approval_token: token, approved: approved }
  end

  def with_provider
    values = { "DATAFORSEO_ENABLED" => "true", "DATAFORSEO_LOGIN" => "fixture", "DATAFORSEO_PASSWORD" => "fixture",
      "DATAFORSEO_AI_SITE_ID" => @site.id.to_s, "DATAFORSEO_AI_SITE_HOST" => @site.host, "DATAFORSEO_AI_WEB_COUNTRY" => "GB",
      "DATAFORSEO_AI_WEB_ENGINES" => SAMPLE::CORE_ENGINES.join(","), "DATAFORSEO_AI_WEB_PROMPT" => QUESTION,
      "DATAFORSEO_DAILY_TASK_LIMIT" => "4", "DATAFORSEO_31_DAY_TASK_LIMIT" => "10" }
    previous = ENV.to_h.slice(*values.keys)
    ENV.update(values)
    calls = @calls
    responder = method(:provider_response)
    fake = Class.new(Tracking::DataForSeo) do
      define_method(:request) do |_verb, path, body, **|
        calls << [path, body.sole]
        responder.call(path, body.sole)
      end
    end
    stub_const(Tracking, :DataForSeo, fake) { yield }
  ensure
    values.each_key { |key| ENV[key] = previous[key] }
  end

  def provider_response(path, fields)
    data = fields.stringify_keys
    if path.include?("/serp/")
      assert_equal [QUESTION, 123, true], fields.values_at(:keyword, :location_code, :load_async_ai_overview)
      result = data.slice("keyword", "location_code", "language_code").merge("items" => [
        { "type" => "ai_overview", "page" => 1, "references" => [{ "url" => "https://garden.example/target-page" }] } ])
    else
      engine = path.split("/")[3]
      assert_equal "Market: GB. #{QUESTION}", fields.fetch(:user_prompt)
      data["se"] = engine
      annotations = { "gemini" => [{ "direct_url" => "https://agency.example/" }],
        "chat_gpt" => [{ "url" => "https://www.garden.example/target-page" }], "perplexity" => [] }.fetch(engine)
      result = { "model_name" => fields.fetch(:model_name), "web_search" => true, "items" => [
        { "type" => "message", "sections" => [{ "type" => "text", "text" => "private fixture answer", "annotations" => annotations }] } ] }
    end
    { "tasks" => [{ "id" => "09041216-1444-0612-0000-7eaf4493f783", "status_code" => 20000, "data" => data, "result" => [result] }] }
  end
end
