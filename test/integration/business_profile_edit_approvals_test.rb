require "test_helper"
require "open3"
require "tempfile"

class BusinessProfileEditApprovalsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  setup do
    travel_to Time.utc(2026, 7, 1, 9)
    @owner = User.create!(email: "profile-approval@example.test", password: "profile-approval-test-password")
    @workspace = Workspace.create!(name: "Profile fixture")
    @membership = @workspace.memberships.create!(user: @owner, role: "owner")
    @site = @workspace.sites.create!(name: "Fixture heating", host: "profile.example", location: "Bath")
    post login_path, params: { session: { email: @owner.email, password: "profile-approval-test-password" } }
  end

  test "a verified change matches an earlier owner approval and includes all three scoped links" do
    baseline = reading("Old provider name", phone: "01225 000000")
    travel 1.hour
    get local_business_profile_path
    assert_select "#profile-changes a[href=?]", source_snapshot_path(baseline), text: "View verified baseline"
    assert_select "#profile-changes form[action=?]", approve_profile_edit_seo_workflows_path
    twice = { baseline_id: baseline.id, field: "name", expected_value: "New provider name" }
    2.times { post approve_profile_edit_seo_workflows_path, params: { profile_edit: twice } }
    approval = @site.business_profile_edit_approvals.sole
    approval_path = profile_edit_seo_workflows_path(approval_id: approval.id)
    assert_redirected_to approval_path
    follow_redirect!
    assert_select "h1", text: "Approved Business Profile edit"
    assert_select "a[href=?]", source_snapshot_path(baseline)
    assert_no_match(/New provider name|#{approval.expected_digest}/, response.body)
    assert_equal @owner, approval.approved_by

    travel 1.day
    prior = reading("Old provider name", phone: "01225 000000", address: "Private fixture address")
    travel 1.day
    current = reading("New provider name", phone: "01225 111111", address: nil)
    post run_seo_workflows_path, params: { template: "M3" }
    follow_redirect!
    assert_select "li", text: /Business name changed.*Matches an approved edit/ do
      assert_select "a[href=?]", source_snapshot_path(current), text: "View source"
      assert_select "a[href=?]", source_snapshot_path(prior), text: "View comparison sample"
      assert_select "a[href=?]", approval_path, text: "View approval record"
    end
    assert_select "li", text: /Phone changed.*No matching approval/ do
      assert_select "a", text: "View approval record", count: 0
    end
    assert_equal "attention", SeoWorkflowNotification.sole.kind

    get export_evidence_seo_workflows_path
    assert_includes response.body, approval_path
    assert_no_match(/New provider name|#{approval.expected_digest}/, response.body)

    get seo_workflows_path
    assert_select "#workflow-evidence a[href=?]", download_brain_vault_seo_workflows_path
    assert_no_enqueued_jobs { get download_brain_vault_seo_workflows_path }
    entries = profile_archive_entries
    note = entries.fetch("Searchdesk M3 Business Profile changes 2026-07-03.md")
    assert_includes note, "Business name changed. Matches an approved edit."
    assert_includes note, "Phone changed. No matching approval. Review this change."
    assert_includes note, "Address returned empty. No matching approval. Review this change."
    assert_not_includes note, "Address · Not covered"
    assert_includes note, "Opening hours · Not covered by either reading."
    assert_includes note, "#{source_snapshot_path(prior)})"
    assert_includes note, "#{source_snapshot_path(current)})"
    assert_includes note, "#{approval_path})"
    assert_includes note, "#{seo_workflow_path(@site.seo_workflow_runs.sole)})"
    assert_includes entries.fetch("_index.md"), "[[Searchdesk M3 Business Profile changes 2026-07-03]]"
    assert_no_match(/New provider name|Old provider name|01225 111111|Private fixture address|#{approval.expected_digest}|fixture-place-scope/, entries.to_json)

    travel 1.day
    reading("Old provider name", phone: "01225 111111")
    travel 1.day
    reading("New provider name", phone: "01225 111111")
    get evidence_preview_seo_workflows_path(template: "M3")
    assert_select "li", text: /Business name changed.*No matching approval/
    assert_select "a", text: "View approval record", count: 0
  end

  test "an expected edit is bound to its provider scope and workspace, and cannot approve an already captured change" do
    baseline = reading("Old provider name")
    travel 1.hour
    post approve_profile_edit_seo_workflows_path,
      params: { profile_edit: { baseline_id: baseline.id, field: "name", expected_value: "New provider name" } }
    approval = @site.business_profile_edit_approvals.sole
    travel 1.day
    current = reading("New provider name")
    later = Time.current + 1.hour
    approval.update!(approved_at: later)
    get evidence_preview_seo_workflows_path(template: "M3")
    assert_select "li", text: /Business name changed.*No matching approval/

    approval.update!(approved_at: baseline.updated_at, scope_digest: "other-verified-place")
    get evidence_preview_seo_workflows_path(template: "M3")
    assert_select "li", text: /Business name changed.*No matching approval/
    assert_select "a[href=?]", source_snapshot_path(current)

    foreign_user = User.create!(email: "foreign-profile@example.test", password: "foreign-profile-test-password")
    other = Workspace.create!(name: "Other workspace")
    other.memberships.create!(user: foreign_user, role: "owner")
    other.sites.create!(name: "Other site", host: @site.host, location: "York")
    post login_path, params: { session: { email: foreign_user.email, password: "foreign-profile-test-password" } }
    get profile_edit_seo_workflows_path(approval_id: approval.id)
    assert_response :not_found
    post approve_profile_edit_seo_workflows_path, params: { profile_edit: { baseline_id: baseline.id, field: "name", expected_value: "New provider name" } }
    assert_redirected_to setup_seo_workflows_path(profile_edit: "1", anchor: "M3")
    assert_match(/latest verified reading/, flash[:alert])
    assert_equal 1, BusinessProfileEditApproval.count
  end

  test "a matching change on its own completes without an attention alert and managers cannot approve" do
    baseline = reading("Old provider name")
    travel 1.hour
    opts = { profile_edit: { baseline_id: baseline.id, field: "name", expected_value: "New provider name" } }
    @membership.update!(role: "manager")
    post approve_profile_edit_seo_workflows_path, params: opts
    assert_response :forbidden
    @membership.update!(role: "owner")
    post approve_profile_edit_seo_workflows_path, params: opts
    travel 1.day
    reading("New provider name")
    post run_seo_workflows_path, params: { template: "M3" }
    assert_equal "complete", SeoWorkflowNotification.sole.kind
  end

  test "baseline-only M3 and dated authorised imports keep their coverage and links separate" do
    first = reading("Private fixture name")
    post run_seo_workflows_path, params: { template: "M3" }
    assert_no_enqueued_jobs { get download_brain_vault_seo_workflows_path }
    baseline = profile_archive_entries.fetch("Searchdesk M3 Business Profile changes 2026-07-01.md")
    assert_includes baseline, "This sample establishes a baseline"
    assert_includes baseline, "Business name · No comparable prior reading."
    assert_includes baseline, "#{source_snapshot_path(first)})"
    assert_not_includes baseline, "Prior reading]"

    before = import_profile("name,Private fixture original\ncategory,Heating engineer\n")
    travel 1.day
    after = import_profile("name,Private fixture updated\nwebsite,https://profile.example\n")
    post run_seo_workflows_path, params: { template: "M3" }
    assert_no_enqueued_jobs { get download_brain_vault_seo_workflows_path }
    entries = profile_archive_entries
    note = entries.fetch("Searchdesk M3 Business Profile changes 2026-07-02.md")
    assert_includes note, "Business name changed. Approval matching unavailable for imported readings."
    assert_includes note, "Category · Not covered by the current reading."
    assert_includes note, "Website · Not covered by the prior reading."
    assert_includes note, "#{source_snapshot_path(before)})"
    assert_includes note, "#{source_snapshot_path(after)})"
    assert_no_match(/Private fixture original|Private fixture updated|Private fixture name/, entries.to_json)
  end

  private

  def import_profile(rows)
    Tempfile.create(["profile-fixture", ".csv"]) do |file|
      file.write("field,value\n" + rows)
      file.flush
      post import_evidence_seo_workflows_path, params: { kind: "profile_fields", observed_on: Date.current.iso8601,
        export: Rack::Test::UploadedFile.new(file.path, "text/csv") }
    end
    @site.source_snapshots.where(provider: SeoWorkflows::EvidenceImport::PROVIDER).order(id: :desc).first!
  end

  def profile_archive_entries
    assert_response :success
    assert_equal "application/zip", response.media_type
    output, error, status = Open3.capture3("python3", "-c", <<~'PYTHON', stdin_data: response.body, binmode: true)
      import io, json, sys
      from pathlib import PurePosixPath
      from zipfile import ZipFile
      with ZipFile(io.BytesIO(sys.stdin.buffer.read())) as vault:
          print(json.dumps({PurePosixPath(name).name: vault.read(name).decode()
                            for name in vault.namelist()
                            if "/wiki/gbp/" in name or ("/.raw/sources/searchdesk/" in name and name.endswith(".json"))}))
    PYTHON
    assert status.success?, error
    JSON.parse(output)
  end

  def reading(name, phone: nil, **other_fields)
    day = Time.current.in_time_zone(@site.time_zone).to_date
    attributes = { "name" => name, "phone" => phone, "matched" => true, "place_id" => "ChIJfakePlace" }
      .merge(other_fields.stringify_keys)
    summary = LocalSeoData::BusinessProfile.summary(attributes, place_id: "ChIJfakePlace", site: @site)
    @site.source_snapshots.create!(provider: "DataForSEO", external_id: "M3-#{day}", observed_on: day,
      title: "Google Business Profile sample", scope: "Fictional profile verification",
      metrics: summary.merge("kind" => "gbp_monitor", "state" => "captured", "sandbox" => false,
        "host" => @site.host, "scope_digest" => "fixture-place-scope", "period_on" => day.iso8601))
  end
end
