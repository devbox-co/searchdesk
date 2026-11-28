require "test_helper"
require "active_support/testing/constant_stubbing"

class M5ClaudeTest < ActionDispatch::IntegrationTest
  include ActiveSupport::Testing::ConstantStubbing
  include ActiveJob::TestHelper

  SAMPLE = SeoWorkflows::AiVisibilitySample
  QUESTION = "Where can I repair a boiler in Bath?"

  setup do
    @owner = User.create!(email: "claude-owner@example.test", password: "fixture-claude-password")
    workspace = Workspace.create!(name: "Claude fixture")
    workspace.memberships.create!(user: @owner, role: "owner")
    @site = workspace.sites.create!(name: "Fixture Heating", host: "heating.example", location: "Bath",
      rank_location_verified_at: Time.current, rank_location_name: "Bath", rank_location_code: 123, rank_country_code: "GB")
    @requests = []
    post login_path, params: { session: { email: @owner.email, password: "fixture-claude-password" } }
  end

  test "Claude requires a separate on-demand approval and reuses citation and mention scoring" do
    with_provider do
      enable_claude
      @site.update!(m5_brand_aliases: { "host" => @site.host, "aliases" => ["Fixture Heating"] })
      revision = SAMPLE.web_settings(@site).fetch(:revision)
      get setup_seo_workflows_path
      assert_select "#M5 summary", "Review one Claude sample"
      assert_select "#approve-claude-sample[checked]", false
      assert_no_enqueued_jobs(only: SeoAiVisibilitySampleJob) do
        post sample_ai_visibility_seo_workflows_path, params: { engine: "claude", revision: revision }
      end
      assert_empty @site.source_snapshots
      assert_empty @requests

      assert_enqueued_jobs(1, only: SeoAiVisibilitySampleJob) do
        post sample_ai_visibility_seo_workflows_path, params: { engine: "claude", revision: revision, approved: "1" }
      end
      sample = @site.source_snapshots.sole
      2.times { SeoAiVisibilitySampleJob.perform_now(sample.id, @owner.id) }
      assert_equal 1, @requests.size
      assert_equal ["captured", true], sample.reload.metrics.values_at("status", "site_cited")
      assert_equal "mentioned", sample.metrics.dig("brand_mention", "status")
      refute_match(/Fixture Heating can help|fixture-path/, sample.metrics.to_json)
      get source_snapshot_path(sample)
      assert_select "p", /Site link observed: yes/
      assert_select "p", "Brand mention: mentioned."
    end
  end

  test "a legacy four-engine approval never silently adds a billable Claude task" do
    with_provider do
      travel_to Time.utc(2026, 6, 20, 12) do
        revision = SAMPLE.monitor_settings(@site).fetch(:revision)
        assert_equal SAMPLE.web_settings(@site).fetch(:revision), revision
        patch approve_ai_visibility_schedule_seo_workflows_path, params: { revision: revision, approved: "1" }
        assert_equal revision, @site.ai_visibility_schedule.settings_revision
      end
      travel_to Time.utc(2026, 7, 1, 10) do
        enable_claude
        assert_no_enqueued_jobs(only: SeoAiVisibilitySampleJob) { SeoAiVisibilityScheduleJob.perform_now }
        assert_empty @site.source_snapshots
        refute @site.ai_visibility_schedule.reload.enabled?
        settings = SAMPLE.monitor_settings(@site)
        assert_not_equal settings.fetch(:sample_revision), settings.fetch(:revision)
        patch approve_ai_visibility_schedule_seo_workflows_path, params: { revision: settings.fetch(:revision), approved: "1" }
        assert @site.ai_visibility_schedule.reload.enabled?
      end
      travel_to Time.utc(2026, 8, 1, 10) do
        SeoAiVisibilityScheduleJob.perform_now
        cycle = SeoWorkflows::AiVisibilityCycle.scope(@site).sole
        assert_equal (SAMPLE::CORE_ENGINES + ["claude"]).sort, cycle.metrics.fetch("engines").sort
        assert_equal 5, cycle.metrics.fetch("samples").size
        claude = @site.source_snapshots.find(cycle.metrics.fetch("samples").fetch("claude"))
        SeoAiVisibilitySampleJob.perform_now(claude.id, @owner.id)
        rows = SeoWorkflows::AiVisibilityCycle.new(cycle.reload).rows
        assert_equal 5, rows.size
        assert_match(/Site link observed: yes/, rows.find { |row| row.fetch("source").start_with?("Claude") }.fetch("text"))
        assert_equal 1, @requests.size
      end
    end
  end

  private

  def enable_claude
    ENV["DATAFORSEO_AI_WEB_ENGINES"] = (SAMPLE::CORE_ENGINES + ["claude"]).join(",")
  end

  def with_provider
    values = { "DATAFORSEO_ENABLED" => "true", "DATAFORSEO_LOGIN" => "fixture", "DATAFORSEO_PASSWORD" => "fixture",
      "DATAFORSEO_AI_SITE_ID" => @site.id.to_s, "DATAFORSEO_AI_SITE_HOST" => @site.host,
      "DATAFORSEO_AI_WEB_COUNTRY" => "GB", "DATAFORSEO_AI_WEB_ENGINES" => SAMPLE::CORE_ENGINES.join(","),
      "DATAFORSEO_AI_WEB_PROMPT" => QUESTION, "DATAFORSEO_DAILY_TASK_LIMIT" => "10", "DATAFORSEO_31_DAY_TASK_LIMIT" => "30" }
    previous = ENV.to_h.slice(*values.keys)
    ENV.update(values)
    handler = method(:provider_response)
    client = Class.new(Tracking::DataForSeo) do
      define_method(:request) { |verb, path, body, **| handler.call(verb, path, body.sole) }
    end
    stub_const(Tracking, :DataForSeo, client) { yield }
  ensure
    values.each_key { |key| ENV[key] = previous[key] }
  end

  def provider_response(verb, path, fields)
    @requests << [verb, path]
    assert_equal [:post, "/v3/ai_optimization/claude/llm_responses/live"], [verb, path]
    assert_equal ["claude-haiku-4-5-20251001", "Market: GB. #{QUESTION}", "GB", true, true],
      fields.values_at(:model_name, :user_prompt, :web_search_country_iso_code, :web_search, :force_web_search)
    { "tasks" => [{ "id" => "09041216-1444-0612-0000-7eaf4493f783", "status_code" => 20000,
      "data" => fields.stringify_keys.merge("se" => "claude"), "result" => [
        { "model_name" => fields.fetch(:model_name), "web_search" => true, "output_tokens" => 42, "items" => [
          { "type" => "message", "sections" => [{ "type" => "text", "text" => "Fixture Heating can help.",
            "annotations" => [{ "url" => "https://heating.example/fixture-path" }] }] }
        ] }
      ] }] }
  end
end
