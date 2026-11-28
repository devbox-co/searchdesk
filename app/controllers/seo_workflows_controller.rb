class SeoWorkflowsController < ApplicationController
  before_action :require_workspace_owner, except: %i[overview index setup citation_checklist show competitor_capture
    competitor_reviews competitor_ads competitor_ad_capture local_services_capture evidence_preview open_rollup_location profile_edit]
  before_action :load_template, only: %i[run schedule]
  before_action :load_run, only: %i[show review update_business_profile_post update_review_reply refresh_draft record_delivery preview_delivery confirm_delivery cancel_delivery publish]

  content_security_policy(only: :show) do |policy|
    if @run.business_profile_post? && workspace_owner?
      origins = SeoWorkflows::BusinessProfilePost.photo_origins(@run.result)
      policy.img_src :self, :data, *origins
    end
  end

  def overview
    now = Time.current
    @work = SeoWork.new(site: current_site, can_manage: can_manage_site?, owner: workspace_owner?, now: now)
    @worker_health = Schedules::WorkerMonitor.new(now: now).health
    no_store
  end

  def index
    no_store
    @now = Time.current.in_time_zone(current_site.time_zone)
    @templates = SeoWorkflows::Catalogue::TEMPLATES.values
    @evidence_kind = params[:evidence].presence_in(SeoWorkflows::EvidenceImport::KINDS.keys)
    @import_for = workflow_import_context(@evidence_kind)
    results = visible_runs
    @notifications = SeoWorkflowNotification.where(seo_workflow_run_id: results.select(:id))
      .order(created_at: :desc, id: :desc).limit(15).includes(:seo_workflow_run)
    @runs = results.order(created_at: :desc, id: :desc).limit(30)
    @schedules_by_template = current_site.seo_workflow_schedules.index_by(&:template_key)
    @latest_by_template = results.latest_by_template.index_by(&:template_key) if @schedules_by_template.any?
    @runs_needing_review = results.awaiting_owner_review(@now).limit(30)
  end

  def setup
    @templates = SeoWorkflows::Catalogue::TEMPLATES
  end

  def citation_checklist
    @entries = SeoWorkflows::CitationChecklist.new(current_site).entries
  end

  def mark_citation_fix
    SeoWorkflows::CitationChecklist.mark!(site: current_site, owner: current_user, snapshot_id: params[:snapshot_id],
      directory: params[:directory], issue: params[:issue])
    redirect_to citation_checklist_seo_workflows_path, notice: "Fix marked. It still needs confirmation from a later audit.", status: :see_other
  rescue SeoWorkflows::CitationChecklist::Unavailable => error
    redirect_to citation_checklist_seo_workflows_path, alert: error.message, status: :see_other
  end

  def evidence_preview
    key = params[:template]
    return head :not_found unless SeoWorkflows::Catalogue::PREVIEW_KEYS.include?(key)

    response.headers["Cache-Control"] = "no-store"
    @template = SeoWorkflows::Catalogue.fetch(key)
    now = Time.current
    @day = now.in_time_zone(current_site.time_zone).to_date
    @day = @template.period_on(@day) if key == "M2"
    @start = @template.period_start(@day)
    @rows = SeoWorkflows::Report.new(site: current_site, template: @template, day: @day, now: now).rows
  end

  def approve_profile_edit
    options = params.expect(profile_edit: %i[baseline_id field expected_value clear])
    @approval = BusinessProfileEditApproval.record!(site: current_site, owner_id: current_user.id, baseline_id: options[:baseline_id],
      field: options[:field], expected_value: options[:expected_value], clear: options[:clear] == "1")
    redirect_to profile_edit_seo_workflows_path(approval_id: @approval.id),
      notice: "Expected profile edit approved.", status: :see_other
  rescue BusinessProfileEditApproval::Unavailable => error
    redirect_to workflow_feedback_path("M3", setup_seo_workflows_path(profile_edit: "1", anchor: "M3"), anchor: "profile-changes"), alert: error.message, status: :see_other
  end

  def profile_edit
    response.headers["Cache-Control"] = "no-store"
    @approval = current_site.business_profile_edit_approvals.where(site_host: current_site.host).find(params[:approval_id])
  end

  def recover_competitor_evidence
    series_id = params[:series_id]
    series = Tracking::SerpEvidenceRecovery.available_series(current_site, feature: "P2").find { |candidate| candidate.id.to_s == series_id }
    return head :not_found unless series

    SeoCompetitorEvidenceJob.perform_later(current_site.id, series.id, current_user.id)
    redirect_to workflow_feedback_path("P2", setup_seo_workflows_path(anchor: "P2")), notice: "Evidence recovery queued. Check the current-period preview after the worker finishes.", status: :see_other
  end

  def recover_local_services_evidence
    series = Tracking::SerpEvidenceRecovery.available_series(current_site, feature: "M4")
      .find { |candidate| candidate.id.to_s == params[:series_id] }
    return head :not_found unless series

    SeoLocalServicesEvidenceJob.perform_later(current_site.id, series.id, current_user.id)
    redirect_to workflow_feedback_path("M4", setup_seo_workflows_path(anchor: "M4")),
      notice: "Local Services Ads evidence recovery queued.", status: :see_other
  end

  def local_services_capture
    @capture = SeoWorkflows::LocalServicesPanels.scope(current_site).find(params[:capture_id])
    @series = @capture.tracking_series
    @sample = @capture.evidence.fetch(Tracking::GoogleLocalServices::KEY)
  end

  def update_m5_brand_aliases
    input = params.permit(:site_id, :site_host, :aliases)
    aliases = SeoWorkflows::BrandMentions.parse(input[:aliases])
    current_site.with_lock do
      unless current_site.id.to_s == input[:site_id] && current_site.host == input[:site_host] &&
          current_site.workspace.memberships.exists?(user_id: current_user.id, role: "owner")
        raise SeoWorkflows::BrandMentions::InvalidAliases, "The selected site changed. Reopen M5 before saving aliases."
      end

      current_site.update!(m5_brand_aliases: { "host" => current_site.host, "aliases" => aliases })
    end
    redirect_to workflow_feedback_path("M5", setup_seo_workflows_path(anchor: "m5-brand-mentions"), anchor: "m5-brand-mentions"), notice: "Brand aliases saved.", status: :see_other
  rescue SeoWorkflows::BrandMentions::InvalidAliases => error
    redirect_to workflow_feedback_path("M5", setup_seo_workflows_path(anchor: "m5-brand-mentions"), anchor: "m5-brand-mentions"), alert: error.message, status: :see_other
  end

  def sample_ai_visibility
    if params[:engine] == SeoWorkflows::AiVisibilitySample::CLAUDE && params[:approved] != "1"
      raise SeoWorkflows::AiVisibilitySample::Unavailable, "Approve one billable Claude sample first."
    end

    SeoWorkflows::AiVisibilitySample.request(site: current_site, owner_id: current_user.id,
      engine: params[:engine], revision: params[:revision])
    redirect_to workflow_feedback_path("M5", setup_seo_workflows_path(anchor: "M5"), anchor: "ai-samples"), notice: "AI sample queued. Check Recent AI samples for the result.", status: :see_other
  rescue SeoWorkflows::AiVisibilitySample::Unavailable => error
    redirect_to workflow_feedback_path("M5", setup_seo_workflows_path(anchor: "M5"), anchor: "ai-samples"), alert: error.message, status: :see_other
  end

  def approve_ai_visibility_schedule
    unless params[:approved] == "1"
      raise SeoWorkflows::AiVisibilitySample::Unavailable, "Confirm the use of monthly DataForSEO requests first."
    end

    AiVisibilitySchedule.approve!(site: current_site, owner_id: current_user.id, revision: params[:revision])
    redirect_to workflow_feedback_path("M5", setup_seo_workflows_path(anchor: "M5"), anchor: "ai-samples"), notice: "Monthly citation monitoring enabled.", status: :see_other
  rescue SeoWorkflows::AiVisibilitySample::Unavailable => error
    redirect_to workflow_feedback_path("M5", setup_seo_workflows_path(anchor: "M5"), anchor: "ai-samples"), alert: error.message, status: :see_other
  end

  def pause_ai_visibility_schedule
    current_site.with_lock { current_site.ai_visibility_schedule&.update!(enabled: false, paused_reason: "paused") }
    redirect_to workflow_feedback_path("M5", setup_seo_workflows_path(anchor: "M5"), anchor: "ai-samples"), notice: "Monthly citation monitoring paused.", status: :see_other
  end

  def maps_visibility_alerts
    thresholds = params.expect(site: %i[m1_solv_drop_threshold m1_rank_drop_threshold])
    if current_site.update(thresholds)
      redirect_to workflow_feedback_path("M1", setup_seo_workflows_path(anchor: "M1"), anchor: "maps-visibility-alerts"), notice: "Maps visibility thresholds saved.", status: :see_other
    else
      redirect_to workflow_feedback_path("M1", setup_seo_workflows_path(anchor: "M1"), anchor: "maps-visibility-alerts"),
        alert: "Enter a threshold between 0.01 and 100 or leave it blank.", status: :see_other
    end
  end

  def recurring_maps_scan
    options = params.expect(recurring_scan: %i[approved connection_revision keyword_id size radius frequency first_on credit_limit])
    unless options.delete(:approved) == "1"
      raise LocalFalcon::ScanCollection::Unavailable, "Confirm the recurring use of Local Falcon credits first."
    end

    LocalFalconScanSchedule.approve!(site: current_site, owner_id: current_user.id,
      connection_revision: options[:connection_revision], keyword_id: options[:keyword_id], size: options[:size],
      radius: options[:radius], frequency: options[:frequency], first_on: options[:first_on], credit_limit: options[:credit_limit])
    redirect_to workflow_feedback_path("M1", setup_seo_workflows_path(maps_schedule: "1", anchor: "M1"), anchor: "maps-scan-settings", maps_schedule: "1"), notice: "Recurring Local Falcon scans enabled.", status: :see_other
  rescue LocalFalcon::ScanCollection::Unavailable => error
    redirect_to workflow_feedback_path("M1", setup_seo_workflows_path(maps_schedule: "1", anchor: "M1"), anchor: "maps-scan-settings", maps_schedule: "1"), alert: error.message, status: :see_other
  end

  def pause_recurring_maps_scan
    LocalFalconScanSchedule.pause!(current_site)
    redirect_to workflow_feedback_path("M1", setup_seo_workflows_path(maps_schedule: "1", anchor: "M1"), anchor: "maps-scan-settings", maps_schedule: "1"), notice: "Recurring Local Falcon scans paused.", status: :see_other
  end

  def request_maps_scan
    unless params[:approved] == "1"
      return redirect_to workflow_feedback_path("M1", setup_seo_workflows_path(anchor: "M1"), anchor: "maps-scan-settings"), alert: "Confirm the use of Local Falcon credits first.", status: :see_other
    end
    receipt = LocalFalcon::ScanCollection.request(site: current_site, owner_id: current_user.id,
      keyword_id: params[:keyword_id], size: params[:size], radius: params[:radius], revision: params[:revision])
    redirect_to source_snapshot_path(receipt), status: :see_other
  rescue LocalFalcon::ScanCollection::Unavailable => error
    redirect_to workflow_feedback_path("M1", setup_seo_workflows_path(anchor: "M1"), anchor: "maps-scan-settings"), alert: error.message, status: :see_other
  end

  def import_maps_grid
    snapshot = LocalFalcon::ScanCollection.import!(site: current_site, key: params[:report_key].to_s.strip)
    redirect_to source_snapshot_path(snapshot), notice: "The verified Google Maps grid is saved.", status: :see_other
  rescue LocalFalcon::ScanCollection::Unavailable, LocalFalcon::Client::Error => error
    redirect_to workflow_feedback_path("M1", setup_seo_workflows_path(anchor: "M1"), anchor: "maps-scan-settings"), alert: error.message, status: :see_other
  end

  def compare_landing_pages
    destination = workflow_feedback_path("E4", setup_seo_workflows_path(anchor: "E4"), anchor: "page-comparison")
    SeoWorkflows::PageComparison.request(site: current_site, owner_id: current_user.id,
      own_url: params[:own_page_url], competitor_url: params[:competitor_page_url])
    redirect_to destination, notice: "Page comparison saved.", status: :see_other
  rescue SeoWorkflows::PageComparison::Unavailable => error
    redirect_to destination, alert: error.message, status: :see_other
  end

  def open_rollup_location
    run = current_site.seo_workflow_runs.where(site_host: current_site.host, template_key: "R3").find(params[:rollup_id])
    entry = SeoWorkflows::Rollup.visible_rows(current_site, run.result).pluck("rollup_location")
      .find { |row| row["report_id"].to_s == params[:report_id].to_s && row["report_id"] }
    raise ActiveRecord::RecordNotFound unless entry

    location = current_workspace.sites.where(host: entry.fetch("host"), seo_workflow_rollup_enabled: true).find(entry.fetch("id"))
    report = location.seo_workflow_runs.where(site_host: location.host, period_on: run.period_on, template_key: "R2",
      status: SeoWorkflows::Rollup::REPORT_STATUSES).find(entry.fetch("report_id"))
    select_current_site(location)
    redirect_to seo_workflow_path(report), status: :see_other
  end

  def show
    @collection = LocalSeoData::Collection.receipt(current_site, @run.template_key, @run.period_on)
    @collection = nil unless @collection&.metrics&.fetch("host", nil) == current_site.host
    if workspace_owner? && %w[E1 E2].include?(@run.template_key)
      @publication_connection = current_site.business_profile_connection
      @publications = BusinessProfilePublication.where(seo_workflow_run: @run).index_by(&:row_index)
    end
    if @run.live_review_reply?
      response.headers["Cache-Control"] = "no-store"
      load_reply_context unless @publications[0]&.status == "published"
    end
  end

  def competitor_ads
    @ads_targets = SeoWorkflows::CompetitorSearchAds.targets(current_site)
    today = Time.current.in_time_zone(current_site.time_zone).to_date
    @ad_captures = SeoWorkflows::CompetitorSearchAds.captures(current_site, (today - 30)..today).limit(40)
    @ad_recovery_series = Tracking::SerpEvidenceRecovery.available_series(current_site, feature: "P2_ADS") if workspace_owner?
  end

  def competitor_ad_capture
    @capture = RankObservation.provider_for(current_site).find(params[:capture_id])
    @ads_targets = SeoWorkflows::CompetitorSearchAds.targets(current_site)
    @ad_sample = SeoWorkflows::CompetitorSearchAds.sample(@capture)
  end

  def save_competitor_ads_target
    destination = if params[:capture_id].present?
      competitor_capture_seo_workflows_path(capture_id: params[:capture_id], anchor: "search-ad-target")
    else
      competitor_ads_seo_workflows_path
    end
    unless params[:confirmed] == "1"
      return redirect_to destination, alert: "Confirm that the public website belongs to this competitor.", status: :see_other
    end

    SeoWorkflows::CompetitorSearchAds.save_target!(current_site, current_user, capture_id: params[:capture_id],
      cid: params[:cid], domain: params[:domain], name: params[:name], site_id: params[:site_id])
    redirect_to competitor_ads_seo_workflows_path, notice: "Competitor website saved.", status: :see_other
  rescue SeoWorkflows::CompetitorSearchAds::InvalidTarget => error
    redirect_to destination, alert: error.message, status: :see_other
  end

  def recover_competitor_ads
    series = Tracking::SerpEvidenceRecovery.available_series(current_site, feature: "P2_ADS")
      .find { |candidate| candidate.id.to_s == params[:series_id] }
    return head :not_found unless series

    SeoCompetitorEvidenceJob.perform_later(current_site.id, series.id, current_user.id, "P2_ADS")
    redirect_to competitor_ads_seo_workflows_path, notice: "Saved Search ad evidence recovery queued.", status: :see_other
  end

  def competitor_reviews
    @review_samples = SeoWorkflows::CompetitorReviews.scope(current_site).order(observed_on: :desc, id: :desc).limit(20)
    @captures = SeoWorkflows::CompetitorPacks.scope(current_site).order("daily_slots.day DESC", id: :desc)
      .includes(daily_slot: { tracking_series: :keyword }).limit(20)
  end

  def competitor_capture
    load_competitor_capture
  end

  def preview_competitor_reviews
    load_competitor_capture
    @review_preview = SeoWorkflows::CompetitorReviews.preview(current_site, @capture, params[:cid], current_user)
    response.headers["Cache-Control"] = "no-store"
    render :competitor_capture
  rescue SeoWorkflows::CompetitorReviews::Unavailable => error
    redirect_to competitor_capture_seo_workflows_path(capture_id: @capture.id), alert: error.message, status: :see_other
  end

  def request_competitor_reviews
    capture = SeoWorkflows::CompetitorPacks.scope(current_site).find(params[:capture_id])
    if params[:approved] != "1"
      return redirect_to competitor_capture_seo_workflows_path(capture_id: capture.id),
        alert: "Approve the billable reviews task first.", status: :see_other
    end

    snapshot = SeoWorkflows::CompetitorReviews.request!(current_site, capture, current_user, params[:approval_token])
    redirect_to source_snapshot_path(snapshot), status: :see_other
  rescue SeoWorkflows::CompetitorReviews::Unavailable => error
    redirect_to competitor_capture_seo_workflows_path(capture_id: capture.id), alert: error.message, status: :see_other
  end

  def run
    day = Time.current.in_time_zone(current_site.time_zone).to_date
    period = @template.period_on(day) || day
    mode = params.fetch(:mode, "saved")
    return head :unprocessable_entity unless %w[saved provider].include?(mode)

    existing = current_site.seo_workflow_runs.find_by(template_key: @template.key, site_host: current_site.host, period_on: period, run_key: "")
    if mode == "provider"
      destination = workflow_feedback_path(@template.key, seo_workflows_path)
      approval = collection_approval(@template.key)
      if !approval || params[:period] != period.iso8601
        return redirect_to destination, alert: "Review the current provider, scope and period before approving collection.", status: :see_other
      end
      if existing && existing.status != "missing_evidence"
        return redirect_to seo_workflow_path(existing), notice: "A report already exists for this period.", status: :see_other
      end

      SeoWorkflowCollectionJob.perform_later(current_site.id, @template.key, period.iso8601, current_user.id, approval.revision)
      return redirect_to destination, notice: "Provider collection queued. Check the result after the worker finishes.", status: :see_other
    end

    if existing && @template.key == "R3"
      existing.refresh_rollup!
      return redirect_to seo_workflow_path(existing)
    end

    if existing&.status == "complete" && @template.key == "M1"
      existing.refresh_maps_report!
      return redirect_to seo_workflow_path(existing)
    end

    if existing&.status == "complete" && @template.key == "R1"
      existing.refresh_weekly_report!
      return redirect_to seo_workflow_path(existing)
    end

    if existing&.status == "complete" && @template.key == "M2"
      existing.refresh_review_report!
      return redirect_to seo_workflow_path(existing)
    end

    record = existing && existing.status != "missing_evidence" ? existing :
      SeoWorkflowRun.generate!(site: current_site, template: @template, day: period)
    redirect_to seo_workflow_path(record), status: :see_other
  end

  def schedule
    return head :unprocessable_entity if @template.cadence == :on_demand

    destination = workflow_feedback_path(@template.key, seo_workflows_path)
    case params[:enabled]
    when "1"
      if LocalSeoData::Collection.scheduled?(current_site, @template.key) && !collection_approval(@template.key)
        return redirect_to destination, alert: "Review the current provider and approve recurring charges first.", status: :see_other
      end
      current_site.seo_workflow_schedules.create_or_find_by!(template_key: @template.key)
    when "0"
      current_site.seo_workflow_schedules.where(template_key: @template.key).destroy_all
    else
      return head :unprocessable_entity
    end
    redirect_to destination, notice: "SEO task schedule saved.", status: :see_other
  end

  def rollup
    return head :unprocessable_entity unless %w[0 1].include?(params[:enabled])

    current_site.update!(seo_workflow_rollup_enabled: params[:enabled] == "1")
    redirect_to workflow_feedback_path("R3", seo_workflows_path, anchor: "workflow-location-rollup"),
      notice: "Location rollup preference saved.", status: :see_other
  end

  def slack
    webhook = params[:webhook].to_s.strip
    return head :unprocessable_entity if webhook.present? && !SeoWorkflows::SlackWebhook.valid?(webhook)

    current_site.update!(seo_slack_webhook: webhook.presence, seo_slack_revision: webhook.present? ? SecureRandom.uuid : nil)
    redirect_to seo_workflows_path, status: :see_other, notice: webhook.present? ? "Slack alerts connected." : "Slack alerts disconnected."
  end

  def notifications
    preference = params[:enabled]
    return head :unprocessable_entity unless %w[0 1].include?(preference)
    return head :forbidden if preference == "1" && current_user.email_verified_at.blank?

    current_site.update!(seo_workflow_email_owner_id: current_user.id) if preference == "1"
    current_site.update!(seo_workflow_email_owner_id: nil) if preference == "0"
    redirect_to seo_workflows_path, notice: "Notification preference saved.", status: :see_other
  end

  def export_evidence
    response.headers["Cache-Control"] = "no-store"
    send_data JSON.pretty_generate(SeoWorkflows::EvidenceBundle.new(current_site).build),
      type: "application/json", filename: "searchdesk-seo-evidence.json", disposition: "attachment"
  end

  def brain_action_plan
    response.headers["Cache-Control"] = "private, no-store"
    as_of = Time.current.in_time_zone(current_site.time_zone).to_date
    @plan = SeoWorkflows::BrainActionPlan.new(SeoWorkflows::EvidenceBundle.new(current_site).build, as_of: as_of).build
  end

  def brain_refresh_queue
    response.headers["Cache-Control"] = "private, no-store"
    @queue = SeoWorkflows::BrainRefreshQueue.build(current_site)
  rescue SeoWorkflows::BrainRefreshQueue::Unavailable
    Rails.logger.error("Searchdesk Local SEO Brain refresh queue generation failed")
    render :brain_refresh_queue, status: :service_unavailable
  end

  def download_brain_vault
    response.headers["Cache-Control"] = "private, no-store"
    host = ENV["APP_HOST"].presence || ENV["RENDER_EXTERNAL_HOSTNAME"].presence
    origin = host ? "#{ENV.fetch('APP_PROTOCOL', request.scheme)}://#{host}" : request.base_url
    archive = SeoWorkflows::BrainVaultDownload.build(current_site, origin: origin)
    send_data archive, filename: "#{current_site.host}-local-seo-brain.zip", type: "application/zip",
      disposition: "attachment"
  rescue SeoWorkflows::BrainVaultDownload::NoEvidence
    redirect_to seo_workflows_path(vault: "empty", anchor: "workflow-evidence"),
      alert: "Save an eligible SEO report or M1 Maps grid, save an M3 comparison or E3 audit, or add recent M2 review evidence or another supported receipt before downloading your vault. Monthly and quarterly reports require approval."
  rescue SeoWorkflows::BrainVaultDownload::InvalidVault => error
    @validation_issues = error.issues
    @validation_total = error.total
    render :brain_vault_validation, status: :unprocessable_content
  rescue SeoWorkflows::BrainVaultDownload::Unavailable
    Rails.logger.error("Searchdesk Local SEO Brain vault generation failed")
    render plain: "The vault could not be generated. Try downloading it again.", status: :service_unavailable
  end

  def download_brain_demo_vault
    response.headers["Cache-Control"] = "private, no-store"
    archive = SeoWorkflows::BrainVaultDownload.build_demo
    send_data archive, filename: "searchdesk-local-seo-brain-demo.zip", type: "application/zip", disposition: "attachment"
  rescue SeoWorkflows::BrainVaultDownload::Unavailable, SeoWorkflows::BrainVaultDownload::InvalidVault,
    SeoWorkflows::BrainVaultDownload::NoEvidence
    Rails.logger.error("Searchdesk Local SEO Brain demo vault generation failed")
    render plain: "The demo vault could not be generated. Try downloading it again.", status: :service_unavailable
  end

  def business_profile_json
    response.headers["Cache-Control"] = "private, no-store"
  end

  def preview_business_profile_json
    business_profile_json
    importer = SeoWorkflows::BusinessProfileJsonImport.new(current_site)
    @profile_reading = importer.preview(upload: params[:profile_export], observed_on: params[:observed_on])
    @preview_token = importer.preview_token(@profile_reading, owner: current_user)
    render :business_profile_json
  rescue SeoWorkflows::BusinessProfileJsonImport::InvalidExport => error
    flash.now[:alert] = error.message
    render :business_profile_json, status: :unprocessable_content
  end

  def save_business_profile_json
    unless params[:confirmed_profile] == "1"
      return redirect_to business_profile_json_seo_workflows_path,
        alert: "Confirm that you may use the export and that the listing belongs to the selected site.", status: :see_other
    end

    snapshot = SeoWorkflows::BusinessProfileJsonImport.new(current_site).save!(params[:preview_token], owner: current_user)
    redirect_to source_snapshot_path(snapshot), notice: "Business Profile evidence receipt ready.", status: :see_other
  rescue SeoWorkflows::BusinessProfileJsonImport::InvalidExport => error
    redirect_to business_profile_json_seo_workflows_path, alert: error.message, status: :see_other
  end

  def citation_csv
    response.headers["Cache-Control"] = "private, no-store"
  end

  def preview_citation_csv
    citation_csv
    @citation_reading, @preview_token = SeoWorkflows::CitationCsvImport.new(current_site, owner: current_user)
      .preview(upload: params[:citation_export], observed_on: params[:observed_on])
    render :citation_csv
  rescue SeoWorkflows::EvidenceImport::InvalidExport => error
    flash.now[:alert] = error.message
    render :citation_csv, status: :unprocessable_content
  end

  def save_citation_csv
    unless params[:confirmed_export] == "1"
      return redirect_to citation_csv_seo_workflows_path, alert: "Confirm that you may use the audit for this business.",
        status: :see_other
    end

    snapshot = SeoWorkflows::CitationCsvImport.new(current_site, owner: current_user).save!(params[:preview_token])
    redirect_to source_snapshot_path(snapshot), notice: "Citation audit receipt ready.", status: :see_other
  rescue SeoWorkflows::EvidenceImport::InvalidExport => error
    redirect_to citation_csv_seo_workflows_path, alert: error.message, status: :see_other
  end

  def import_evidence
    snapshot = SeoWorkflows::EvidenceImport.call(site: current_site, kind: params[:kind],
      observed_on: params[:observed_on], upload: params[:export], confirmed_profile: params[:confirmed_profile] == "1")
    redirect_to source_snapshot_path(snapshot), notice: "Derived evidence saved.", status: :see_other
  rescue SeoWorkflows::EvidenceImport::InvalidExport => error
    key = workflow_import_context(params[:kind])
    path = if key
      helpers.workflow_import_path(params[:kind], key: key)
    elsif params[:kind] == SeoWorkflows::TrustpilotReviews::KIND
      seo_workflows_path(evidence: SeoWorkflows::TrustpilotReviews::KIND, anchor: "workflow-evidence")
    else
      seo_workflows_path
    end
    redirect_to path, alert: error.message, status: :see_other
  end

  def refresh_draft
    refreshed = @run.refresh_evidence_draft!(user: current_user)
    notice = refreshed ? "Draft refreshed. Review the updated evidence and wording." : "No changes were made to the draft."
    redirect_to seo_workflow_path(@run), notice: notice, status: :see_other
  end

  def update_business_profile_post
    index = Integer(params[:row_index].to_s, 10, exception: false)
    saved = @run.update_business_profile_post!(index: index, user: current_user, revision: params[:revision],
      photo_urls: params[:photo_urls], action_type: params[:action_type], action_url: params[:action_url])
    message = saved ? { notice: "Post preview updated. Review the photo and button before approving." } :
      { alert: "This draft changed or can no longer be edited. Open the current draft." }
    redirect_to seo_workflow_path(@run, anchor: "post-preview-#{index}"), status: :see_other, **message
  rescue SeoWorkflows::BusinessProfilePost::Invalid => error
    redirect_to seo_workflow_path(@run, anchor: "post-preview-#{index}"), status: :see_other, alert: error.message
  end

  def update_review_reply
    saved = @run.update_review_reply!(user: current_user, revision: params[:revision], text: params[:reply_text])
    message = saved ? { notice: "Reply saved. Review the preview before approving." } :
      { alert: "This draft changed or can no longer be edited. Open the current draft." }
    redirect_to seo_workflow_path(@run), status: :see_other, **message
  rescue SeoWorkflows::ReviewReply::Unavailable => error
    redirect_to seo_workflow_path(@run), alert: error.message, status: :see_other
  end

  def review
    if @run.live_review_reply? && params[:decision] == "approve" && @run.effective_status == "awaiting_approval" &&
        @run.draft_revision == params[:revision] && SeoWorkflows::ReviewReply.valid_text?(@run.result.first["text"])
      SeoWorkflows::ReviewReply.context(@run)
    end
    if @run.review!(decision: params[:decision], user: current_user, revision: params[:revision])
      redirect_to seo_workflow_path(@run), notice: "Review decision saved.", status: :see_other
    else
      redirect_to seo_workflow_path(@run), alert: "This draft changed or can no longer be reviewed. Open the current version before making a decision.", status: :see_other
    end
  rescue SeoWorkflows::ReviewReply::Unavailable => error
    redirect_to seo_workflow_path(@run), alert: error.message, status: :see_other
  end

  def record_delivery
    if @run.record_delivery!(user: current_user)
      redirect_to seo_workflow_path(@run), notice: "Manual delivery recorded.", status: :see_other
    else
      redirect_to seo_workflow_path(@run), alert: "Approve this report before recording delivery.", status: :see_other
    end
  end

  def preview_delivery
    return head :unprocessable_entity unless params[:recipient].is_a?(String)

    delivery = SeoWorkflowReportDelivery.preview!(run: @run, user: current_user, recipient: params[:recipient])
    return head :conflict unless delivery

    redirect_to seo_workflow_path(@run), status: :see_other
  rescue ActiveRecord::RecordInvalid
    redirect_to seo_workflow_path(@run), alert: "Enter one valid email address.", status: :see_other
  end

  def confirm_delivery
    delivery = SeoWorkflowReportDelivery.find_by!(seo_workflow_run: @run, id: params[:delivery_id])
    return head :conflict unless delivery.confirm!(user: current_user)

    redirect_to seo_workflow_path(@run), notice: "Report queued for delivery.", status: :see_other
  end

  def cancel_delivery
    delivery = SeoWorkflowReportDelivery.find_by!(seo_workflow_run: @run, id: params[:delivery_id])
    return head :conflict unless delivery.cancel_preview!(user: current_user)

    redirect_to seo_workflow_path(@run), status: :see_other
  end

  def publish
    index = Integer(params[:row_index].to_s, 10, exception: false)
    BusinessProfilePublication.confirm!(run: @run, index: index, user: current_user,
      expected_grant: params[:grant], revision: params[:revision])
    redirect_to seo_workflow_path(@run), status: :see_other
  rescue BusinessProfilePublication::NotEligible => error
    redirect_to seo_workflow_path(@run), status: :see_other, alert: error.message
  end

  private

  def workflow_import_context(kind)
    key = params[:import_for]
    key if SeoWorkflows::SetupGuide::ENTRIES[key]&.imports&.include?(kind)
  end

  def collection_approval(key)
    approval = LocalSeoData::Collection.approval_details(current_site, key)
    approval if approval && params[:approved] == "1" && params[:revision] == approval.revision
  end

  def workflow_feedback_path(key, legacy, anchor: nil, maps_schedule: nil)
    return legacy unless params[:return_to] == "section" || (key == "E4" && params[:origin] == "website")

    helpers.workflow_section_return(key, anchor: anchor, filters: params, maps_schedule: maps_schedule)
  end

  def load_competitor_capture
    @capture = SeoWorkflows::CompetitorPacks.scope(current_site).find(params[:capture_id])
    @series = @capture.tracking_series
    @sample = @capture.evidence.fetch(Tracking::GoogleLocalPack::KEY)
    @review_monitoring_enabled = workspace_owner? && SeoWorkflows::CompetitorReviews.enabled?(current_site)
  end

  def load_template
    @template = SeoWorkflows::Catalogue::TEMPLATES[params[:template]]
    head :unprocessable_entity unless @template&.available?
  end

  def load_run
    @run = visible_runs.find(params[:id])
  end

  def visible_runs
    scope = SeoWorkflowRun.for_current_site(current_site)
    workspace_owner? ? scope : scope.where(run_key: "")
  end

  def load_reply_context
    @reply_context = SeoWorkflows::ReviewReply.context(@run)
  rescue SeoWorkflows::ReviewReply::Unavailable => error
    @reply_context_error = error.message
  end
end
