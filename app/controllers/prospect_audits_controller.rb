class ProspectAuditsController < ApplicationController
  before_action :require_workspace_owner
  before_action -> { response.headers["Cache-Control"] = "no-store" }

  def index
    @audits = audits.order(created_at: :desc).limit(30)
  end

  def new
    @audit = audits.build
  end

  def create
    input = params.expect(prospect_audit: %i[target_host business_name market keyword provider dataforseo_revision])
    scope = Tracking::ProspectSearch.scope_for_approval(current_site, input[:dataforseo_revision]) if input[:provider] == "dataforseo"
    if input[:provider] == "dataforseo" && !scope
      @audit = audits.build(input.except(:provider, :dataforseo_revision).to_h)
      @audit.errors.add(:base, "The approved DataForSEO market is unavailable or has changed.")
      return render :new, status: :unprocessable_entity
    end

    @audit = ProspectAudit.request_for(site: current_site, user: current_user,
      attributes: input.except(:provider, :dataforseo_revision).to_h, provider: input[:provider].in?(%w[1 dataforseo]),
      dataforseo_scope: scope)
    if @audit.persisted?
      if @audit.website_status == "queued"
        ProspectAuditJob.perform_later(@audit.id)
      elsif @audit.provider_status == "queued" && %w[complete partial failed].include?(@audit.website_status)
        ProspectAuditProviderJob.perform_later(@audit.id)
      end
      redirect_to prospect_audit_path(@audit), status: :see_other
    else
      render :new, status: :unprocessable_entity
    end
  rescue ActiveRecord::RecordInvalid => error
    @audit = error.record
    render :new, status: :unprocessable_entity
  end

  def show
    load_report
  end

  def preview_maps
    load_report
    return back_to_maps if @maps.grid || @maps.receipt

    inputs = params.permit(:place_id, :size, :radius)
    @maps_preview = @maps.preview!(owner: current_user, place: inputs[:place_id].to_s.strip, size: inputs[:size], radius: inputs[:radius])
    if @maps_preview
      render :show
    else
      back_to_maps(notice: "A matching Local Falcon grid was saved. No credits were used.")
    end
  rescue LocalFalcon::Client::Error, LocalFalcon::ScanCollection::Unavailable => error
    back_to_maps(alert: error.message)
  end

  def request_maps
    load_report
    unless params[:approved] == "1"
      return back_to_maps(alert: "Confirm the use of Local Falcon credits first.")
    end

    @maps.request!(owner: current_user, token: params[:approval_token])
    back_to_maps
  rescue LocalFalcon::ScanCollection::Unavailable => error
    back_to_maps(alert: error.message)
  end

  def preview_ai_visibility
    load_report
    inputs = params.permit(:engine, :question)
    @ai_preview = @prospect_ai.preview!(owner: current_user, engine: inputs[:engine], question: inputs[:question].to_s.strip)
    if @ai_preview
      render :show
    else
      back_to_ai_visibility(notice: "A matching saved M5 sample was attached. No DataForSEO task was submitted.")
    end
  rescue SeoWorkflows::AiVisibilitySample::Unavailable => error
    back_to_ai_visibility(alert: error.message)
  end

  def request_ai_visibility
    load_report
    unless params[:approved] == "1"
      return back_to_ai_visibility(alert: "Approve one billable DataForSEO sample first.")
    end

    sample = @prospect_ai.request!(owner: current_user, token: params[:approval_token])
    if sample.metrics["reused_snapshot_id"]
      back_to_ai_visibility(notice: "A matching saved M5 sample was attached. No DataForSEO task was submitted.")
    else
      back_to_ai_visibility
    end
  rescue SeoWorkflows::AiVisibilitySample::Unavailable => error
    back_to_ai_visibility(alert: error.message)
  end

  def check_citations
    @audit = audits.find(params[:id])
    unless params[:approved] == "1"
      raise LocalSeoData::ProspectCitations::Unavailable, "Confirm the use of Local SEO Data credits first."
    end

    scope = Tracking::ProspectSearch.scope_for_approval(current_site, params[:dataforseo_revision]) if params[:citation_provider] == "dataforseo"
    if params[:citation_provider] == "dataforseo" && !scope
      raise LocalSeoData::ProspectCitations::Unavailable, "The approved DataForSEO market is unavailable or has changed."
    end
    LocalSeoData::ProspectCitations.request!(audit: @audit, owner: current_user, address: params[:public_address],
      phone: params[:public_phone], dataforseo_scope: scope)
    ProspectAuditCitationJob.perform_later(@audit.id) if @audit.citation_status == "queued"
    redirect_to prospect_audit_path(@audit, anchor: "directory-checks"), status: :see_other
  rescue ActiveJob::EnqueueError, SolidQueue::Job::EnqueueError
    redirect_to prospect_audit_path(@audit, anchor: "directory-checks"), notice: "Directory check saved. The worker will try queuing it again.", status: :see_other
  rescue LocalSeoData::ProspectCitations::Unavailable => error
    redirect_to prospect_audit_path(@audit, anchor: "directory-checks"), alert: error.message, status: :see_other
  end

  private

  def load_report
    @audit = audits.find(params[:id])
    @maps = LocalFalcon::ProspectMaps.new(@audit)
    @prospect_ai = SeoWorkflows::ProspectAiVisibility.new(@audit)
  end

  def back_to_maps(**flash)
    redirect_to prospect_audit_path(@audit, anchor: "maps-visibility"), status: :see_other, **flash
  end

  def back_to_ai_visibility(**flash)
    redirect_to prospect_audit_path(@audit, anchor: "ai-visibility"), status: :see_other, **flash
  end

  def audits
    current_site.prospect_audits.where(site_host: current_site.host)
  end
end
