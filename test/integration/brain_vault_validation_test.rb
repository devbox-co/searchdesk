require "test_helper"
require "fileutils"
require "tmpdir"

class BrainVaultValidationTest < ActionDispatch::IntegrationTest
  setup do
    password = "long-fixture-owner-password"
    owner = User.create!(email: "vault-owner@example.test", password: password)
    workspace = Workspace.create!(name: "Fixture workshop")
    workspace.memberships.create!(user: owner, role: "owner")
    @site = workspace.sites.create!(name: "Fixture Workshop", host: "workshop.example", location: "Bath")
    @site.seo_workflow_runs.create!(template_key: "R1", status: "complete", site_host: @site.host,
      period_on: 7.days.ago.to_date, result: [{ "source" => "Weekly performance", "text" => "Fixture report",
                                               "weekly_performance" => { "coverage" => "partial" } }])
    post login_path, params: { session: { email: owner.email, password: password } }
  end

  test "a clean vault downloads before and after a broken export is repaired" do
    get seo_workflows_path
    assert_select "#workflow-evidence a[href=?]", download_brain_vault_seo_workflows_path
    assert_vault_download

    with_fixture_runtime do |upstream|
      wiki = Pathname(upstream).join("assets/template-brain/wiki")
      hot = wiki.join("hot.md")
      hub = wiki.join("deliverables/_index.md")
      original_hot = hot.read
      original_hub = hub.read
      hot.write(original_hot.sub(/\A---\n.*?\n---\n/m, "") + "\n[[Missing fixture note]]\n")
      hub.write(original_hub.sub(/^title:.*\n/, ""))

      stub_const(SeoWorkflows::BrainVaultDownload, :UPSTREAM, upstream) do
        get download_brain_vault_seo_workflows_path
        assert_response :unprocessable_content
        assert_equal "text/html", response.media_type
        assert_nil response.headers["Content-Disposition"]
        assert_includes response.headers.fetch("Cache-Control"), "no-store"
        assert_select "h1", text: "Local SEO Brain vault needs fixes"
        assert_select "h3", text: "Broken note link"
        assert_select "h3", text: "Missing note metadata"
        assert_select "h3", text: "Missing metadata fields"
        assert_select "code", text: "wiki/hot.md", count: 2
        assert_select "code", text: "Missing fixture note"
        assert_select "code", text: "wiki/deliverables/_index.md"
        assert_select "code", text: "title"
        assert_not_includes response.body, upstream
        assert_select "a[href=?]", download_brain_vault_seo_workflows_path, text: "Retry vault download"

        hot.write(original_hot)
        hub.write(original_hub)
        assert_vault_download
      end
    end
  end

  test "a linter failure does not deliver a vault or display internals" do
    with_fixture_runtime do |upstream|
      File.unlink(File.join(upstream, "scripts/lint_vault.py"))
      stub_const(SeoWorkflows::BrainVaultDownload, :UPSTREAM, upstream) do
        get download_brain_vault_seo_workflows_path
        assert_response :service_unavailable
        assert_nil response.headers["Content-Disposition"]
        assert_not_includes response.body, upstream
      end
    end
  end

  private

  def with_fixture_runtime
    source = Pathname(SeoWorkflows::BrainVaultDownload::UPSTREAM)
    Dir.mktmpdir do |upstream|
      %w[scripts assets LICENSE THIRD_PARTY_NOTICES.md].each do |name|
        FileUtils.cp_r(source.join(name), upstream)
      end
      yield upstream
    end
  end

  def assert_vault_download
    get download_brain_vault_seo_workflows_path
    assert_response :success
    assert_equal "application/zip", response.media_type
    assert_includes response.headers.fetch("Content-Disposition"), "workshop.example-local-seo-brain.zip"
    assert response.body.start_with?("PK\x03\x04")
  end
end
