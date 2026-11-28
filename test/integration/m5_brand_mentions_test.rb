require "test_helper"
require "active_support/testing/constant_stubbing"

class M5BrandMentionsTest < ActionDispatch::IntegrationTest
  include ActiveSupport::Testing::ConstantStubbing
  include ActiveJob::TestHelper

  PROMPT = "Where can I repair my boiler in Bath?"
  SAMPLE = SeoWorkflows::AiVisibilitySample

  setup do
    @owner = User.create!(email: "m5-mentions@example.test", password: "fixture-m5-password")
    workspace = Workspace.create!(name: "M5 mention fixture")
    @membership = workspace.memberships.create!(user: @owner, role: "owner")
    @site = workspace.sites.create!(name: "Bright Wells Heating", host: "heating.example", location: "Bath",
      rank_location_verified_at: Time.current, rank_location_name: "Bath, England, United Kingdom",
      rank_location_code: 123, rank_country_code: "GB")
    @calls = []
    post login_path, params: { session: { email: @owner.email, password: "fixture-m5-password" } }
  end

  test "owners save site-specific aliases without provider work, and other accounts cannot change them" do
    get setup_seo_workflows_path
    assert_select "#M5 a#m5-brand-mentions[href=?]", visibility_ai_path(anchor: "m5-brand-mentions")
    get visibility_ai_path
    assert_select "#m5-brand-mentions textarea[name=aliases]"
    assert_no_enqueued_jobs { set_aliases("Bright Wells Heating\r\nBright-Wells\nBRIGHT WELLS\n") }
    assert_redirected_to setup_seo_workflows_path(anchor: "m5-brand-mentions")
    aliases = ["Bright Wells Heating", "Bright-Wells"]
    assert_equal aliases, SeoWorkflows::BrandMentions.aliases(@site.reload)
    set_aliases("https://heating.example")
    assert_match(/without links/, flash[:alert])
    assert_equal aliases, SeoWorkflows::BrandMentions.aliases(@site.reload)

    other_owner = User.create!(email: "other-m5-mentions@example.test", password: "fixture-m5-password")
    other_workspace = Workspace.create!(name: "Other M5 workspace")
    other_workspace.memberships.create!(user: other_owner, role: "owner")
    other_site = other_workspace.sites.create!(name: "Other", host: @site.host, location: "Bath")
    post login_path, params: { session: { email: other_owner.email, password: "fixture-m5-password" } }
    set_aliases("Other Heating")
    assert_match(/selected site changed/, flash[:alert])
    assert_empty other_site.reload.m5_brand_aliases

    post login_path, params: { session: { email: @owner.email, password: "fixture-m5-password" } }
    @membership.update!(role: "viewer")
    get visibility_ai_path
    assert_select "#m5-brand-mentions textarea", false
    set_aliases("")
    assert_response :forbidden
    assert_equal aliases, SeoWorkflows::BrandMentions.aliases(@site.reload)

    @membership.update!(role: "owner")
    set_aliases("")
    assert_empty SeoWorkflows::BrandMentions.aliases(@site.reload)
    assert_empty @site.source_snapshots
  end

  test "existing samples score brand mentions independently of citation coverage across all four engines" do
    with_provider do
      travel_to Time.utc(2026, 6, 25, 12) do
        settings = SAMPLE.web_settings(@site)
        old = @site.source_snapshots.create!(provider: SAMPLE::PROVIDER, external_id: "legacy-m5",
          title: "Saved earlier sample", observed_on: Date.current - 1, scope: "Fictional previously saved citation sample.",
          metrics: { "host" => @site.host, "engine" => "chatgpt", "model" => "gpt-4.1-mini", "country" => "GB",
            "status" => "captured", "site_cited" => true, "citation_count" => 2 })
        assert_no_enqueued_jobs { set_aliases("Bright Wells Heating\nBright Wells") }
        assert_equal settings.fetch(:revision), SAMPLE.web_settings(@site.reload).fetch(:revision)

        expected = { SAMPLE::GOOGLE => ["mentioned", false], "gemini" => ["text_unavailable", nil],
          "perplexity" => ["not_mentioned", true], "chatgpt" => ["mentioned", nil] }
        samples = expected.to_h do |engine, (mention, citation)|
          post sample_ai_visibility_seo_workflows_path, params: { engine: engine, revision: settings.fetch(:revision) }
          assert_redirected_to setup_seo_workflows_path(anchor: "M5")
          snapshot = @site.source_snapshots.find_by!(external_id: "#{engine}-2026-06-25")
          2.times { SeoAiVisibilitySampleJob.perform_now(snapshot.id, @owner.id) }
          metrics = snapshot.reload.metrics
          assert_equal "captured", metrics.fetch("status")
          assert_equal mention, metrics.dig("brand_mention", "status")
          citation.nil? ? assert_nil(metrics["site_cited"]) : assert_equal(citation, metrics["site_cited"])
          assert_match(/\A[a-f0-9]{64}\z/, metrics.dig("brand_mention", "aliases_digest"))
          refute_match(/Bright Wells|Bright-Wells|Fictional answer|other\.example|private-path/, metrics.to_json)
          [engine, snapshot]
        end
        assert_equal 4, @calls.size

        get source_snapshot_path(samples.fetch("chatgpt"))
        assert_select "p", "No usable citation URLs returned."
        assert_select "p", "Brand mention: mentioned."
        get source_snapshot_path(old)
        assert_select "p", /Site link observed: yes/
        assert_select "p", "Brand mention: unavailable (mention data was not recorded)."
        get evidence_preview_seo_workflows_path(template: "M5")
        assert_select "li", /Site link observed: yes.*Brand mention: not mentioned/m
        assert_select "li", /No usable citation URLs returned.*Brand mention: mentioned/m
        refute old.reload.metrics.key?("brand_mention")

        cycle = @site.source_snapshots.create!(provider: SeoWorkflows::AiVisibilityCycle::PROVIDER, external_id: "fixture-monthly-cycle",
          title: "Saved monthly cycle", observed_on: Date.current, scope: "Private scheduled fixture.",
          metrics: { "host" => @site.host, "status" => "complete", "samples" => { "chatgpt" => samples.fetch("chatgpt").id }, "gaps" => {} })
        chat = samples.fetch("chatgpt")
        chat.update!(metrics: chat.metrics.merge("cycle_id" => cycle.id))
        get source_snapshot_path(cycle)
        assert_select "li", /Coverage gap.*No usable citation URLs returned.*Brand mention: mentioned/m
      end
    end
  end

  private

  def set_aliases(value)
    patch update_m5_brand_aliases_seo_workflows_path, params: { site_id: @site.id.to_s, site_host: @site.host, aliases: value }
  end

  def with_provider
    values = { "DATAFORSEO_ENABLED" => "true", "DATAFORSEO_LOGIN" => "fixture", "DATAFORSEO_PASSWORD" => "fixture",
      "DATAFORSEO_AI_SITE_ID" => @site.id.to_s, "DATAFORSEO_AI_SITE_HOST" => @site.host, "DATAFORSEO_AI_WEB_COUNTRY" => "GB",
      "DATAFORSEO_AI_WEB_ENGINES" => SAMPLE::CORE_ENGINES.join(","), "DATAFORSEO_AI_WEB_PROMPT" => PROMPT,
      "DATAFORSEO_DAILY_TASK_LIMIT" => "5", "DATAFORSEO_31_DAY_TASK_LIMIT" => "20" }
    previous = ENV.to_h.slice(*values.keys)
    ENV.update(values)
    responder = method(:provider_response)
    client = Class.new(Tracking::DataForSeo) do
      define_method(:request) { |_verb, path, body, **| responder.call(path, body.sole) }
    end
    stub_const(Tracking, :DataForSeo, client) { yield }
  ensure
    values.each_key { |key| ENV[key] = previous[key] }
  end

  def provider_response(path, fields)
    @calls << path
    data = fields.stringify_keys
    if path.include?("/serp/")
      result = data.slice("keyword", "location_code", "language_code").merge("items" => [
        { "type" => "ai_overview", "page" => 1, "references" => [{ "url" => "https://other.example/" }],
          "items" => [{ "type" => "ai_overview_expanded_element", "components" => [
            { "type" => "ai_overview_expanded_component", "text" => "Fictional answer. Bright-Wells can assist." }
          ] }] }
      ])
    else
      engine = path.split("/")[3]
      data["se"] = engine
      answer, annotation, tokens = {
        "chat_gpt" => ["Fictional answer: **Ｂright Wells Heating** can help.", [], 20],
        "gemini" => ["Incomplete response", [], 200],
        "perplexity" => ["Bright Wellstone is a different business. Visit https://heating.example/Bright-Wells.\n\n### Sources\nBright Wells Heating",
          [{ "url" => "https://heating.example/private-path", "title" => "Bright Wells Heating" }], 60]
      }.fetch(engine)
      result = { "model_name" => fields.fetch(:model_name), "web_search" => true, "output_tokens" => tokens,
        "items" => [{ "type" => "message", "sections" => [{ "type" => "text", "text" => answer, "annotations" => annotation }] }] }
    end
    { "tasks" => [{ "id" => "09041216-1444-0612-0000-7eaf4493f783", "status_code" => 20000, "data" => data, "result" => [result] }] }
  end
end
