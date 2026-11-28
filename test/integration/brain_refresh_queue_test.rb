require "test_helper"
require "fileutils"
require "tmpdir"

class BrainRefreshQueueTest < ActionDispatch::IntegrationTest
  setup do
    @password = "long-fixture-owner-password"
    @user = User.create!(email: "brain-owner@example.test", password: @password)
    workspace = Workspace.create!(name: "Fixture workshop")
    @membership = workspace.memberships.create!(user: @user, role: "owner")
    @site = workspace.sites.create!(name: "Fixture workshop", host: "workshop.example", location: "Tokyo", time_zone: "Asia/Tokyo")
    post login_path, params: { session: { email: @user.email, password: @password } }
  end

  test "the pinned evaluator gives sources and claims their site-local review state and linked evidence" do
    Dir.mktmpdir do |root|
      FileUtils.cp_r Rails.root.join("test/fixtures/brain_refresh_queue").glob("*"), root
      FileUtils.cp_r File.join(SeoWorkflows::BrainRefreshQueue::UPSTREAM, "scripts"), root

      travel_to Time.utc(2026, 11, 26, 16) do
        queue = SeoWorkflows::BrainRefreshQueue.build(@site, upstream: root)
        assert_equal "2026-11-27", queue.fetch("as_of")
        assert_equal "2026-11-01", queue.fetch("snapshot_as_of")
        assert_equal [%w[old overdue], %w[today due]], queue.fetch("source").map { |row| row.values_at("id", "state") }
        assert_equal %w[check-name check-phone check-hours], queue.fetch("claim").pluck("id")

        dependent, scheduled, inactive = queue.fetch("claim")
        assert_equal "2026-11-25", dependent.fetch("refresh_due")
        assert_includes dependent.fetch("reason"), "An evidence source is due"
        assert_equal [["Supporting evidence", "https://example.test/checklist", false],
                      ["Contradicting evidence", "https://example.test/listing-policy", true]],
                     dependent.fetch("evidence").map { |reference| reference.values_at("role", "url", "sets_deadline") }
        assert_includes scheduled.fetch("reason"), "claim has reached its scheduled review deadline"
        assert_equal "needs_input", inactive.fetch("state")
        assert_equal [nil, true], inactive.fetch("evidence").sole.values_at("url", "inactive")
      end
    end
  end

  test "the clean pinned snapshot passes both checks and keeps unsupported claims visible" do
    travel_to Time.utc(2026, 10, 15, 8) do
      get brain_refresh_queue_seo_workflows_path
      assert_response :success
      assert_select "#ledger-checks p", text: /Ledger validation and generated evidence checks passed/
      assert_select "#coverage-gaps p", text: /The coverage matrix matches/
      assert_select "#coverage-gaps a[href$='/references/claim-coverage-matrix.md']"
      assert_select "#coverage-gaps a[href$='/references/claim-ledger.json']", text: "ai-citation-formulas-unsupported"
      assert_select "#knowledge-notes p", text: "No knowledge notes are due for review."
    end
  end

  test "ledger errors and coverage drift link to their evidence while usable dates remain visible" do
    with_pinned_fixture do |root|
      file = root.join("references/source-ledger.json")
      sources = JSON.parse(file.read)
      sources.fetch("sources").first["publisher"] = ""
      file.write(JSON.generate(sources))
      root.join("references/claim-coverage-matrix.md").open("a") { |matrix| matrix.puts("Fixture drift") }

      travel_to Time.utc(2026, 11, 27, 12) do
        get brain_refresh_queue_seo_workflows_path
        assert_response :success
        assert_select "#ledger-checks li", text: /source #1: publisher must be non-empty/
        assert_select "#ledger-checks a[href$='/references/source-ledger.json']"
        assert_select "#coverage-gaps li", text: /The pinned coverage matrix differs/
        assert_select "#knowledge-notes strong", text: "Overdue"
        assert_select "#knowledge-notes h3 a[href*='/assets/template-brain/wiki/']"
        assert_select "#knowledge-notes a[href^='#claim-']"
        assert_not_includes response.body, root.to_s
      end
    end
  end

  test "a missing projection is diagnosed and an unreadable ledger does not look fresh" do
    with_pinned_fixture do |root|
      projection = root.join("references/claim-ledger.md")
      projection.delete

      travel_to Time.utc(2026, 11, 27, 12) do
        get brain_refresh_queue_seo_workflows_path
        assert_response :success
        assert_select "#ledger-checks li", text: /generated evidence file differs/
        assert_select "#ledger-checks a[href$='/references/claim-ledger.md']"

        root.join("references/source-ledger.json").write("{invalid")
        get brain_refresh_queue_seo_workflows_path
        assert_response :success
        assert_select "#ledger-checks a[href$='/references/source-ledger.json']"
        assert_select "h2", text: "Freshness results unavailable"
        assert_select "#knowledge-notes", count: 0
        assert_not_includes response.body, root.to_s
      end
    end
  end

  test "an owner can open the pinned queue from SEO tasks and a viewer cannot" do
    travel_to Time.utc(2026, 11, 27, 12) do
      get seo_workflows_path
      assert_select "a[href=?]", brain_refresh_queue_seo_workflows_path, text: "Open Local SEO Brain refresh queue"
      get brain_refresh_queue_seo_workflows_path
      assert_response :success
      assert_includes response.headers.fetch("Cache-Control"), "no-store"
      assert_select "h1", "Local SEO Brain refresh queue"
      assert_select "time[datetime='2026-11-27']"
      assert_select "#sources a[href^='https://']"
      assert_select "#claims a[href^='https://']"

      @membership.update!(role: "viewer")
      get seo_workflows_path
      assert_select "a[href=?]", brain_refresh_queue_seo_workflows_path, count: 0
      get brain_refresh_queue_seo_workflows_path
      assert_response :forbidden
    end
  end
  private

  def with_pinned_fixture
    installed = SeoWorkflows::BrainRefreshQueue::UPSTREAM
    Dir.mktmpdir do |root|
      FileUtils.cp_r("#{installed}/.", root)
      stub_const(SeoWorkflows::BrainRefreshQueue, :UPSTREAM, root) { yield Pathname(root) }
    end
  end

end
