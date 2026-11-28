module SeoToolsHelper
  WORKFLOW_ICONS = {
    "M1" => :rankings, "M2" => :message, "M3" => :building, "M4" => :target, "M5" => :sparkles,
    "E1" => :file_text, "E2" => :message, "E3" => :list, "E4" => :code, "P1" => :search, "P2" => :layers,
    "R1" => :calendar, "R2" => :file_text, "R3" => :map_pin, "R4" => :rankings
  }.freeze

  GROUP_ICONS = { "visibility" => :rankings, "local-presence" => :building, "website" => :audit,
    "reports" => :file_text, "prospecting" => :search }.freeze

  SUBJECTS = {
    "M1" => [:dashboard, :rankings_path, "weekly ranking movement", { anchor: "weekly-ranking-movement" }],
    "M2" => [:local_presence, :local_reviews_path, "review trends", {}],
    "M3" => [:local_presence, :local_business_profile_path, "profile changes", { anchor: "profile-changes" }],
    "M4" => [:visibility, :visibility_local_services_ads_path, "Local Services Ads", {}],
    "M5" => [:visibility, :visibility_ai_path, "AI visibility", {}],
    "E1" => [:local_presence, :local_business_profile_path, "Business Profile posts", { anchor: "profile-posts" }],
    "E2" => [:local_presence, :local_reviews_path, "reply tools", { anchor: "review-replies" }],
    "E3" => [:local_presence, :citation_checklist_seo_workflows_path, "citation checklist", {}],
    "E4" => [:website, :website_content_path, "content tools", {}],
    "P1" => [:website, :prospect_audits_path, "prospect audits", {}],
    "P2" => [:visibility, :visibility_competitors_path, "competitor monitoring", {}]
  }.merge(ReportsController::PERIODS.to_h do |period, (key, label)|
    [key, [:reports, :reports_path, period == "locations" ? "location reports" : "#{label.downcase} reports", { period: period }]]
  end).freeze

  TOOL_GROUPS = {
    "visibility" => ["Visibility", {
      "M1" => ["Weekly rankings and Maps", "Check keyword movement and compare Google Maps grids.", "geogrid scan organic local falcon"],
      "M4" => ["Local Services Ads", "Check sampled ad positions and weekly changes.", "lsa google ads"],
      "M5" => ["AI visibility", "See which engines mention your business or cite your website.", "ai overviews chatgpt gemini perplexity claude citations"],
      "P2" => ["Competitor monitoring", "Compare local pack results, competitor reviews and sampled Search ads.", "market competitors google"]
    }],
    "local-presence" => ["Local presence", {
      "M2" => ["Review trends", "See review volume, ratings and recurring themes.", "velocity sentiment unanswered google trustpilot"],
      "M3" => ["Business Profile changes", "Compare Google listing details with the verified baseline.", "gbp gmb hours services"],
      "E1" => ["Business Profile posts", "Prepare and review a Google post with photos and a link.", "gbp gmb publish draft"],
      "E2" => ["Reply to reviews", "Choose an unanswered review and prepare a response.", "google review replies draft reputation"],
      "E3" => ["Citation fixes", "Find incorrect, missing or duplicate directory listings.", "audit directories nap name address phone"]
    }],
    "website" => ["Website", {
      "E4" => ["Content and schema", "Review page findings, draft local copy and compare a competitor page.", "audit landing pages structured data json-ld"]
    }],
    "reports" => ["Reports", {
      "R1" => ["Weekly performance report", "Review weekly ranking, Maps and review changes.", "week summary"],
      "R2" => ["Monthly client report", "Review monthly progress, priorities and delivery status.", "month email"],
      "R3" => ["Multi-location report", "Compare results across locations that have opted in.", "all locations portfolio rollup"],
      "R4" => ["Quarterly business review", "Review the last 90 days and set priorities for next quarter.", "quarter qbr"]
    }],
    "prospecting" => ["Prospecting", {
      "P1" => ["Prospect audits", "Audit a prospect’s public site and open previous audits.", "new client prospecting"]
    }]
  }.freeze

  def seo_tool_groups(query)
    terms = query.downcase.split
    TOOL_GROUPS.filter_map do |id, (title, tools)|
      matches = tools.select do |key, entry|
        searchable = [title, key, SeoWorkflows::Catalogue.fetch(key).name, *entry].join(" ").downcase
        terms.all? { |term| searchable.include?(term) }
      end
      [id, title, matches] if matches.any?
    end
  end

  def seo_action(label, path, icon: :arrow_right, primary: false, **options)
    link_to path, class: ["button", "seo-action", ("solid" if primary)], **options do
      safe_join([ui_icon(icon, size: 16), tag.span(label)])
    end
  end

  def seo_jump_links(label, links)
    tag.nav(class: "seo-jump-links", aria: { label: label }) do
      safe_join(links.map do |text, path, icon|
        link_to(path) { safe_join([ui_icon(icon, size: 16), tag.span(text)]) }
      end)
    end
  end

  def seo_tool_destination(key)
    return [setup_seo_workflows_path(anchor: key), "View audit requirements"] if key == "P1" && !workspace_owner?

    path, label = workflow_subject_destination(key)
    [path, "Open #{label}"]
  end

  def workflow_subject_destination(key)
    return [setup_seo_workflows_path(anchor: key), "prospect audit requirements"] if key == "P1" && !workspace_owner?

    subject = SUBJECTS[key]
    return unless subject

    _, route, label, options = subject
    [public_send(route, **options), label]
  end

  def workflow_navigation_section(key)
    SUBJECTS[key]&.first&.to_s
  end

  def workflow_controls_link(key)
    return seo_tool_destination(key) if key == "P1" && !workspace_owner?

    [workflow_section_return(key), "Open workflow controls"]
  end

  def workflow_section_params(key)
    { return_to: "section" }.merge(key == "M1" ? workflow_map_filters(params) : {})
  end

  def workflow_map_filters(values)
    scan = values[:map_scan]
    { rank_device: values[:rank_device].presence_in(%w[desktop mobile]),
      map_scan: (scan if scan.is_a?(String) && scan.bytesize <= 128) }.compact
  end

  def workflow_section_return(key, anchor: nil, filters: {}, maps_schedule: nil)
    if key == "M1"
      return visibility_maps_path(**workflow_map_filters(filters), maps_schedule: maps_schedule,
        anchor: anchor || "workflow-controls-M1")
    end

    _, route, _, options = SUBJECTS.fetch(key)
    public_send(route, **options.merge(anchor: anchor || "workflow-controls-#{key}"))
  end

  def workflow_task_state
    @workflow_task_state ||= SeoWorkflows::TaskState.new(current_site)
  end

  def workflow_import_path(kind, key: nil)
    seo_workflows_path(evidence: kind, import_for: key, anchor: "workflow-evidence")
  end

  def workflow_result_destination(key, run)
    return [seo_workflow_path(run), "View saved result"] if run && run.status != "missing_evidence"

    if SeoWorkflows::Catalogue::PREVIEW_KEYS.include?(key)
      [evidence_preview_seo_workflows_path(template: key), "Preview saved evidence"]
    else
      [setup_seo_workflows_path(anchor: key), "View setup"]
    end
  end
end
