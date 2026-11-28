class SeoWorkflowMailer < ActionMailer::Base
  default from: -> { ENV.fetch("MAIL_FROM", "SEO Workspace <accounts@localhost>") }

  def notification(notification, user)
    mail(to: user.email, subject: "Searchdesk · #{notification.label}", content_type: "text/plain",
      body: "#{notification.label}. Sign in to Searchdesk and select the relevant site to open this task.\n\n#{notification.delivery_links}\n")
  end
  def client_report(delivery)
    run = delivery.seo_workflow_run
    rows = run.result
    monthly = rows.find { |row| row["monthly_performance"] }
    lines = rows.excluding(monthly).map { |row| "#{row.fetch('source')}: #{row.fetch('text')}" }
    if monthly
      report = monthly.fetch("monthly_performance")
      routes = Rails.application.routes.url_helpers
      options = Rails.application.config.action_mailer.default_url_options
      priorities = report.fetch("priorities").each_with_index.map do |item, index|
        "#{index + 1}. #{item.fetch('action')} #{item.fetch('measure')}"
      end
      gaps = "Coverage gaps\n" + report.fetch("gaps").join("\n") if report.fetch("gaps").any?
      lines = [*report.fetch("summary"), gaps, "Next month’s priorities\n#{priorities.join("\n")}",
        "Open the report and evidence: #{routes.seo_workflow_url(run, **options)}", *lines].compact
    end
    body = [run.template.name, "Reporting period through #{run.period_on}", *lines].join("\n\n")
    mail(to: delivery.recipient, subject: "Searchdesk · #{run.template.name}", content_type: "text/plain", body: body)
  end

end
