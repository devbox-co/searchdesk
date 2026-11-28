require "test_helper"
require "active_support/testing/constant_stubbing"

class SeoPageComparisonTest < ActionDispatch::IntegrationTest
  include ActiveSupport::Testing::ConstantStubbing

  test "owners queue a same-service comparison and site members can read its scoped evidence" do
    user = User.create!(email: "comparison-owner@example.test", password: "long-comparison-password")
    workspace = Workspace.create!(name: "Comparison workspace")
    membership = workspace.memberships.create!(user: user, role: "owner")
    site = workspace.sites.create!(name: "Garden clinic", host: "garden.example", location: "Bath")
    other = Workspace.create!(name: "Another workspace").sites.create!(name: "Other clinic", host: "other.example", location: "York")
    post login_path, params: { session: { email: user.email, password: "long-comparison-password" } }

    route = compare_landing_pages_seo_workflows_path
    inputs = { own_page_url: "https://garden.example/consultations", competitor_page_url: "https://clinic.example/consultations" }
    get website_content_path
    assert_select '#page-comparison input[type=submit][value="Compare public pages"]'
    assert_no_difference -> { site.source_snapshots.count } do
      post route, params: inputs.merge(competitor_page_url: "https://clinic.example/consultations?token=no")
    end

    requests = []
    reader = Class.new do
      define_method(:get) do |uri, robots:|
        requests << [uri.host, uri.path]
        if robots
          body = uri.host == "clinic.example" ? "User-agent: *\nDisallow: /consultations\n" : "User-agent: *\n"
          SiteAudits::Fetcher::Response.new(200, nil, "text/plain", "", body)
        else
          body = <<~HTML
            <html><head><title>Consultations</title>
            <script type="application/ld+json">{"@type":"MedicalClinic","url":"https://garden.example/consultations"}</script>
            </head><body><main><h1>Consultation</h1><h2>What happens</h2>
            <p>Visit our clinic.</p><p hidden>Hidden source copy</p></main></body></html>
          HTML
          SiteAudits::Fetcher::Response.new(200, nil, "text/html", "", body)
        end
      end
    end

    stub_const(SiteAudits, :Fetcher, reader, exists: true) do
      reader.const_set(:AGENT, "SearchdeskBot/1.0")
      reader.const_set(:Response, Data.define(:status, :location, :content_type, :robots_header, :body))
      reader.const_set(:Error, Class.new(StandardError))
      assert_difference -> { site.source_snapshots.count }, 1 do
        perform_enqueued_jobs(only: SeoPageComparisonJob) { post route, params: inputs }
        post route, params: inputs
      end
    end
    assert_equal [["garden.example", "/robots.txt"], ["garden.example", "/consultations"], ["clinic.example", "/robots.txt"]], requests
    snapshot = site.source_snapshots.sole
    assert_equal "partial", snapshot.metrics.fetch("status")
    own = snapshot.metrics.fetch("pages").fetch("own")
    assert_equal 6, own.fetch("main_words")
    assert_equal true, own.fetch("storefront_markup")
    refute_includes snapshot.metrics.to_json, "Visit our clinic."

    membership.update!(role: "manager")
    post route, params: inputs
    assert_response :forbidden
    get evidence_preview_seo_workflows_path(template: "E4")
    assert_select "a[href=?]", source_snapshot_path(snapshot)
    get source_snapshot_path(snapshot)
    assert_select "p", text: "Only one page could be read."
    assert_select "p", text: /crawl rules prevent/
    foreign_record = other.source_snapshots.create!(snapshot.attributes.except("id", "site_id", "created_at", "updated_at"))
    get source_snapshot_path(foreign_record)
    assert_response :not_found
  end
  test "E4 renders both selected pages, tracks JavaScript changes and flags blocked resources" do
    user = User.create!(email: "render-owner@example.test", password: "long-comparison-password")
    workspace = Workspace.create!(name: "Rendered page comparison")
    workspace.memberships.create!(user: user, role: "owner")
    site = workspace.sites.create!(name: "Garden clinic", host: "garden.example", location: "Bath")
    post login_path, params: { session: { email: user.email, password: "long-comparison-password" } }
    replies = {
      ["garden.example", "/consultations"] => ["text/html", <<~HTML],
        <!doctype html><html><head><title>Before title</title><link rel="stylesheet" href="/style.css"></head>
        <body><main><h1>Static heading</h1><h2 class="hidden-after-render">Not visible after render</h2><p>Public source wording</p></main>
        <script src="/page.js?ver=1.2"></script></body></html>
      HTML
      ["garden.example", "/style.css"] => ["text/css", ".hidden-after-render { display: none; }"],
      ["garden.example", "/page.js"] => ["text/javascript", <<~JS],
        document.title = "New rendered title";
        document.querySelector("h1").textContent = "Rendered heading";
        document.querySelector("main p").textContent = "New public rendered wording";
        const meta = document.createElement("meta");
        meta.name = "description"; meta.content = "Private fixture description";
        document.head.append(meta);
        const schema = document.createElement("script");
        schema.type = "application/ld+json";
        schema.textContent = JSON.stringify({"@type":"MedicalClinic","url":location.href});
        document.head.append(schema);
      JS
      ["clinic.example", "/consultations"] => ["text/html", <<~HTML]
        <!doctype html><html><head><title>Competitor source</title></head><body>
        <main><h1>Other consultations</h1></main>
        <script src="https://scripts.example/external.js"></script>
        <script src="/restricted.js"></script>
        <script>document.querySelector("main").insertAdjacentHTML("beforeend","<h2>JavaScript heading</h2>");</script>
        </body></html>
      HTML
    }
    requested = []
    reader = Class.new(SiteAudits::Fetcher) do
      define_method(:get) do |uri, robots:, asset: nil|
        requested << [uri.host, uri.request_uri]
        if robots
          SiteAudits::Fetcher::Response.new(200, nil, "text/plain", "", "User-agent: *\nDisallow: /restricted.js")
        else
          type, bytes = replies.fetch([uri.host, uri.path])
          SiteAudits::Fetcher::Response.new(200, nil, type, "", bytes)
        end
      end
    end
    stub_const(SiteAudits, :Fetcher, reader, exists: true) do
      perform_enqueued_jobs(only: SeoPageComparisonJob) do
        post compare_landing_pages_seo_workflows_path, params: {
          own_page_url: "https://garden.example/consultations", competitor_page_url: "https://clinic.example/consultations"
        }
      end
    end

    assert_includes requested, ["garden.example", "/page.js?ver=1.2"]
    assert_includes requested, ["garden.example", "/style.css"]
    refute requested.any? { |host, path| host == "scripts.example" || path == "/restricted.js" }
    snapshot = site.source_snapshots.sole
    own = snapshot.metrics.dig("pages", "own", "render")
    rival = snapshot.metrics.dig("pages", "competitor", "render")
    assert_equal "complete", own.fetch("status"), own.inspect
    assert_equal %w[title description h1 main_words main_headings storefront_markup], own.fetch("changed_fields")
    assert_equal [0, true], own.fetch("signals").values_at("main_headings", "storefront_markup")
    assert_equal "incomplete", rival.fetch("status")
    assert_includes rival.fetch("issues"), "blocked_resources"
    assert_equal 1, rival.dig("signals", "main_headings")
    refute_match(/New rendered title|Private fixture description|Other consultations/, snapshot.metrics.to_json)
    get source_snapshot_path(snapshot)
    assert_select "p", "Rendered checks complete for 1 of 2 pages."
    assert_select "section[aria-label='Your page'] tr", text: /Page title.*Present.*Present.*Changed/
    assert_select "section[aria-label='Competitor page'] p", text: /Render incomplete.*could not be loaded/
    get evidence_preview_seo_workflows_path(template: "E4")
    assert_select "li", text: /Rendered checks complete for 1 of 2 pages/
  end

end
