module IntegrationsHelper
  def integration_settings_link(entry, state)
    case entry.key
    when "google-search-console", "google-analytics"
      name, path = entry.key == "google-search-console" ? ["Search Console", search_console_path] : ["Google Analytics", analytics_path]
      verb = if workspace_owner?
        { absent: "Set up", choose_property: "Finish setting up", reconnect: "Reconnect" }.fetch(state[:phase], "Manage")
      else
        "View"
      end
      ["#{verb} #{name}", path]
    when "local-falcon"
      ["View Local Falcon sync", local_falcon_connection_path]
    when "openai"
      workspace_owner? ? ["OpenAI settings", assistant_settings_path] : ["Open assistant", assistant_path]
    end
  end

  def integration_badge(state)
    tone, icon = case state[:phase]
    when :connected, :linked, :received then ["live", :check]
    when :imported then ["saved", :file_text]
    when :link then ["saved", :external_link]
    when :pending, :ready then ["pending", :calendar]
    when :paused then ["neutral", :minus]
    when :portal then ["neutral", :external_link]
    when :planned then ["neutral", :minus]
    else state[:attention] ? ["attention", :flag] : ["neutral", :info]
    end
    tag.span(class: "badge integration-badge badge-#{tone}") do
      safe_join([ui_icon(icon, size: 14), state[:label]], " ")
    end
  end
end
