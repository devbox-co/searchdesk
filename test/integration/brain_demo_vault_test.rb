require "test_helper"
require "fileutils"
require "open3"
require "tmpdir"

class BrainDemoVaultTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    owner = User.create!(email: "demo-vault-fixture@example.test", password: "fictional-owner-demo-password")
    workspace = Workspace.create!(name: "Private workspace marker")
    @membership = workspace.memberships.create!(user: owner, role: "owner")
    @site = workspace.sites.create!(name: "Private site marker", host: "private-demo-test.example", location: "Bath")
    post login_path, params: { session: { email: owner.email, password: "fictional-owner-demo-password" } }
  end

  test "an owner can download a validated demo without using their site evidence" do
    get seo_workflows_path
    assert_select "#workflow-evidence a[href=?]", download_brain_demo_vault_seo_workflows_path, text: "Download demo vault"
    empty = download_demo
    @site.source_snapshots.create!(provider: "gsc", title: "Private source marker", external_id: "private-demo-fixture",
      scope: "Private scope marker", observed_on: Date.current, metrics: { "clicks" => 78123 })
    populated = download_demo

    assert_equal empty, populated
    root = "searchdesk-demo-vault/wiki"
    assert_includes populated.fetch("#{root}/index.md"), "Harbour Bikes is a fictional workshop."
    assert_includes populated.fetch("#{root}/reports/Searchdesk R1 2026-10-11.md"),
      "[[Searchdesk Fictional weekly rankings 2026-10-11 1|"
    assert_includes populated.fetch("#{root}/reports/Searchdesk R2 2026-09-30.md"),
      "[[Searchdesk Fictional monthly rankings 2026-09-30 4|"
    assert_includes populated.fetch("#{root}/deliverables/Searchdesk Health Scorecard.md"),
      "2 comparable keyword and device pairs"
    assert_includes populated.fetch("#{root}/deliverables/Searchdesk Action Roadmap.md"), "## 1. Google reviews"
    assert_includes populated.fetch("#{root}/deliverables/Searchdesk Next Action.md"),
      "[[Searchdesk Fictional review summary 2026-10-11 3|"
    assert_includes populated.fetch("#{root}/sources/Searchdesk Fictional Maps comparison 2026-10-11 2.md"),
      "Top-three placement fell from five pins to four."
    refute_match(/private-demo-test\.example|Private (workspace|site|source|scope) marker|78123/, populated.to_json)
    refute_match(%r{\]\(https?://[^)]+/(source_snapshots|seo_workflows)/}, populated.to_json)
    raw = populated.find { |name, _| name.include?("/.raw/sources/searchdesk/") }.last
    assert_equal "harbour-bikes.example", JSON.parse(raw).fetch("site_host")
  end

  test "the demo uses the same validator and refuses to send an invalid archive" do
    source = SeoWorkflows::BrainVaultDownload::UPSTREAM
    Dir.mktmpdir do |root|
      %w[scripts assets LICENSE THIRD_PARTY_NOTICES.md].each do |name|
        FileUtils.cp_r(File.join(source, name), root)
      end
      File.open(File.join(root, "assets/template-brain/wiki/index.md"), "a") { |file| file.puts("[[Broken demo fixture link]]") }

      stub_const(SeoWorkflows::BrainVaultDownload, :UPSTREAM, root) do
        get download_brain_demo_vault_seo_workflows_path
        assert_response :service_unavailable
        assert_nil response.headers["Content-Disposition"]
      end
    end

    @membership.update!(role: "viewer")
    get download_brain_demo_vault_seo_workflows_path
    assert_response :forbidden
  end

  private

  def download_demo
    assert_no_enqueued_jobs { get download_brain_demo_vault_seo_workflows_path, params: { site_host: @site.host } }
    assert_response :success
    assert_equal "application/zip", response.media_type
    assert_includes response.headers.fetch("Cache-Control"), "no-store"
    assert_includes response.headers.fetch("Content-Disposition"), "searchdesk-local-seo-brain-demo.zip"
    output, error, status = Open3.capture3("python3", "-c", <<~'PYTHON', stdin_data: response.body, binmode: true)
      import io, json, sys
      from zipfile import ZipFile
      with ZipFile(io.BytesIO(sys.stdin.buffer.read())) as archive:
          print(json.dumps({name: archive.read(name).decode() for name in archive.namelist()
                            if name.endswith((".md", ".json"))}))
    PYTHON
    assert status.success?, error
    JSON.parse(output)
  end
end
