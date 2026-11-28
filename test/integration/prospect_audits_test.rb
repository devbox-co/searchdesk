require "test_helper"
require "active_support/testing/constant_stubbing"

class ProspectAuditsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::ConstantStubbing

  setup do
    @user = User.create!(email: "p1-owner@example.test", password: "long-prospect-fixture-password")
    @workspace = Workspace.create!(name: "Prospect workspace")
    @membership = @workspace.memberships.create!(user: @user, role: "owner")
    @site = @workspace.sites.create!(name: "Agency", host: "agency.example", location: "Bath")
    post login_path, params: { session: { email: @user.email, password: "long-prospect-fixture-password" } }
    @target = { business_name: "Garden Studio", target_host: "www.garden.example", market: "Bath, England",
      keyword: "garden design" }
  end

  test "owner starts P1 from the task list and sees scoped observations after a capped crawl" do
    get seo_workflows_path
    assert_select "#task-P1 a[href=?]", prospect_audits_path(anchor: "workflow-controls-P1"), text: "Prospect audit"
    get prospect_audits_path
    assert_select "#workflow-controls-P1 button", "Run from imported evidence"
    get new_prospect_audit_path
    assert_select "form[action=?] input[type=submit]", prospect_audits_path, count: 1
    with_site_fixture do |requests|
      perform_enqueued_jobs(only: ProspectAuditJob) do
        post prospect_audits_path, params: { prospect_audit: @target }
      end
      assert_equal ["/robots.txt", "/", "/a", "/b", "/c", "/d"], requests
    end
    audit = @site.prospect_audits.sole
    assert_redirected_to prospect_audit_path(audit)
    assert_equal "complete", audit.website_status
    assert_equal "off", audit.provider_status
    refute_includes audit.website_report.to_json, "Discarded body fixture"
    follow_redirect!
    assert_select "h1", text: "Garden Studio"
    assert_select "p", text: /URLs checked: 5 · HTML pages: 5/
    assert_select "li", text: /Missing main heading/
    assert_equal "no-store", response.headers["Cache-Control"]

    assert_no_enqueued_jobs do
      post prospect_audits_path, params: { prospect_audit: @target }
    end
    assert_redirected_to prospect_audit_path(audit)

    @membership.update!(role: "manager")
    get prospect_audit_path(audit)
    assert_response :forbidden
    @membership.update!(role: "owner")
    other = Workspace.create!(name: "Unrelated workspace")
    foreign = other.sites.create!(name: "Unrelated agency", host: @site.host, location: "Bath").prospect_audits.create!(
      site_host: @site.host, requested_by: @user, requested_on: Date.current, **@target)
    get prospect_audit_path(foreign)
    assert_response :not_found
  end

  test "invalid targets and disabled provider collection are rejected before scheduling" do
    assert_no_enqueued_jobs do
      post prospect_audits_path, params: { prospect_audit: @target.merge(target_host: "http://127.0.0.1/private") }
      assert_response :unprocessable_entity
      post prospect_audits_path, params: { prospect_audit: @target.merge(provider: "1") }
      assert_response :unprocessable_entity
    end
    assert_equal 0, @site.prospect_audits.count
  end

  test "optional provider follows asynchronous submit and poll, reserves one paid attempt and discards unverified narrative" do
    env = { "LOCALSEODATA_API_KEY" => "sk_test_fixture", "LOCALSEODATA_SITE_ID" => @site.id.to_s,
      "LOCALSEODATA_SITE_HOST" => @site.host, "LOCALSEODATA_ALLOWED_TASKS" => "P1" }
    saved = env.keys.to_h { |key| [key, ENV[key]] }
    env.each { |key, value| ENV[key] = value }
    get new_prospect_audit_path
    assert_select "#prospect_audit_provider"
    with_site_fixture do
      perform_enqueued_jobs(only: ProspectAuditJob) { post prospect_audits_path, params: { prospect_audit: @target.merge(provider: "1") } }
    end
    audit = @site.prospect_audits.sole
    requests = []
    transport = Class.new(Net::HTTP) do
      define_method(:start) { |&block| block.call(self) }
      define_method(:request) do |req, &receive|
        requests << [address, req.method, req.path, req.body && JSON.parse(req.body)]
        data = if req.method == "POST"
          { job_id: "audit_fixture", status: "pending", poll_url: "https://outside.example/ignore-this" }
        else
          { job_id: "audit_fixture", status: "complete", rating: 4.8, local_pack_position: nil,
            competitors: [{ name: "Bath Landscapes", rank: 2, reviews_count: 99 }],
            organic_positions: [{ keyword: "gardens near Bath", rank: 12 }],
            recommendations: ["Unverified revenue estimate"] }
        end
        reply = Net::HTTPOK.new("1.1", "200", "OK")
        reply.define_singleton_method(:read_body) { |&block| block.call(JSON.generate(status: "success", data: data)) }
        receive.call(reply)
      end
    end

    stub_const(Net, :HTTP, transport) do
      2.times { ProspectAuditProviderJob.perform_now(audit.id) }
      assert_equal "pending", audit.reload.provider_status
      audit.update!(next_poll_at: 1.second.ago)
      ProspectAuditProviderJob.perform_now(audit.id)
    end
    assert_equal [
      ["api.localseodata.com", "POST", "/v1/audit/local", { "business_name" => "Garden Studio", "location" => "Bath, England" }],
      ["api.localseodata.com", "GET", "/v1/audit/local/status/audit_fixture", nil]
    ], requests
    get prospect_audit_path(audit)
    assert_select "li", text: /Bath Landscapes.*Position 2/m
    assert_select "li", text: /gardens near Bath.*Position 12/
    assert_select "dd", text: "Not reported", minimum: 1
    refute_includes response.body, "Unverified revenue estimate"

    post prospect_audits_path, params: { prospect_audit: @target.merge(business_name: "Different studio", provider: "1") }
    assert_response :unprocessable_entity
    assert_equal 1, @site.prospect_audits.count
  ensure
    saved&.each { |key, value| ENV[key] = value }
  end

  test "owners can reserve a separate P1 citation check and see the same findings and coverage as E3" do
    with_citation_environment do
      with_site_fixture do
        perform_enqueued_jobs(only: ProspectAuditJob) { post prospect_audits_path, params: { prospect_audit: @target } }
      end
      audit = @site.prospect_audits.sole
      follow_redirect!
      assert_select "h2", "Directory citation checks"
      assert_select "label", text: /approve up to 38 Local SEO Data credits/
      route = check_citations_prospect_audit_path(audit)
      address = "19 Public Fixture Road, Bath"
      phone = "+44 1632 960000"
      fields = { public_address: address, public_phone: phone, approved: "1" }
      assert_no_enqueued_jobs(only: ProspectAuditCitationJob) do
        post route, params: fields.except(:approved)
        post route, params: fields.merge(public_phone: "invalid")
        @membership.update!(role: "manager")
        post route, params: fields
        assert_response :forbidden
        @membership.update!(role: "owner")
        other = Workspace.create!(name: "Separate workspace")
        foreign = other.sites.create!(name: "Other", host: @site.host, location: "Bath").prospect_audits.create!(
          site_host: @site.host, requested_by: @user, requested_on: Date.current, **@target)
        post check_citations_prospect_audit_path(foreign), params: fields
        assert_response :not_found
      end
      assert_equal "off", audit.reload.citation_status

      assert_enqueued_jobs(1, only: ProspectAuditCitationJob) { post route, params: fields }
      assert_redirected_to prospect_audit_path(audit, anchor: "directory-checks")
      assert_equal "queued", audit.reload.citation_status
      assert_equal({ "address" => address, "phone" => phone }, audit.citation_inputs)
      refute_includes audit.ciphertext_for(:citation_inputs), address
      get prospect_audit_path(audit)
      assert_select "#directory-checks p", "Queued for the worker."
      refute_includes response.body, address

      requests = []
      payload = { status: "success", data: { details: [
        { directory: "google", status: "inconsistent", name_match: false, address_match: false, phone_match: true,
          listed_address: "Discarded fixture address", listing_url: "https://outside.example/untrusted",
          other_listings: [{ name_match: true, address_match: true, phone_match: false }] },
        { directory: "apple", status: "not_found" },
        { directory: "bing", status: "unverified", name_match: true, address_match: nil, phone_match: true },
        { directory: "facebook", status: "check_failed" }
      ] } }
      transport = Class.new(Net::HTTP) do
        define_method(:start) { |&block| block.call(self) }
        define_method(:request) do |req, &receive|
          requests << [address(), req.method, req.path, JSON.parse(req.body)]
          reply = Net::HTTPOK.new("1.1", "200", "OK")
          reply.define_singleton_method(:read_body) { |&block| block.call(JSON.generate(payload)) }
          receive.call(reply)
        end
      end
      stub_const(Net, :HTTP, transport) { 2.times { ProspectAuditCitationJob.perform_now(audit.id) } }
      host, verb, path, sent = requests.sole
      assert_equal ["api.localseodata.com", "POST", "/v1/audit/citation"], [host, verb, path]
      assert_equal [audit.business_name, address, phone, "https://#{audit.target_host}", "none", LocalSeoData::Citations::DIRECTORIES.keys],
        sent.values_at("business_name", "address", "phone", "website", "industry", "directories")
      assert_equal "complete", audit.reload.citation_status
      assert_equal "off", audit.provider_status
      assert_empty audit.citation_inputs
      refute_match(/Discarded fixture address|outside.example|960000/, audit.citation_report.to_json)

      get prospect_audit_path(audit)
      assert_select "#directory-checks p", text: /3 directory results.*12 unavailable.*1 unverified/
      assert_select "#directory-checks li", text: /Critical.*Google.*Name mismatch.*Address mismatch.*Phone mismatch.*Duplicate listings/
      assert_select "#directory-checks li", text: /Apple.*Missing listing/
      assert_select "#directory-checks li", text: /Facebook.*Missing listing/, count: 0
      assert_equal "no-store", response.headers["Cache-Control"]

      another = @site.prospect_audits.create!(site_host: @site.host, requested_by: @user, requested_on: Date.current,
        **@target.merge(business_name: "Another location"))
      assert_no_enqueued_jobs(only: ProspectAuditCitationJob) do
        post route, params: fields
        post check_citations_prospect_audit_path(another), params: fields
      end
      assert_equal "off", another.reload.citation_status
    end
  end

  test "a lost P1 citation response is held and stale jobs never repeat a submission" do
    with_citation_environment do
      audit = @site.prospect_audits.create!(site_host: @site.host, requested_by: @user, requested_on: Date.current, **@target)
      post check_citations_prospect_audit_path(audit), params: {
        public_address: "1 Fictional Road, Bath", public_phone: "+44 1632 960001", approved: "1"
      }
      attempts = []
      client = Class.new do
        define_method(:collect) do |*|
          attempts << true
          raise LocalSeoData::Client::Unavailable
        end
      end
      client.const_set(:Unavailable, LocalSeoData::Client::Unavailable)
      stub_const(LocalSeoData, :Client, client) do
        2.times { ProspectAuditCitationJob.perform_now(audit.id) }
      end
      assert_equal 1, attempts.size
      assert_equal "unconfirmed", audit.reload.citation_status
      assert_empty audit.citation_inputs
      audit.update!(citation_status: "submitting", citation_started_at: 4.minutes.ago)
      assert_no_enqueued_jobs(only: ProspectAuditCitationJob) { ProspectAuditRecoveryJob.perform_now }
      assert_equal "unconfirmed", audit.reload.citation_status
    end
  end

  test "the existing DataForSEO connection renders two explicit approvals and runs a private lookup and directory sample" do
    values = { "DATAFORSEO_ENABLED" => "true", "DATAFORSEO_LOGIN" => "fixture", "DATAFORSEO_PASSWORD" => "fixture",
      "DATAFORSEO_P1_SITE_ID" => @site.id.to_s, "DATAFORSEO_P1_SITE_HOST" => @site.host, "DATAFORSEO_DAILY_TASK_LIMIT" => "2",
      "DATAFORSEO_31_DAY_TASK_LIMIT" => "2", "LOCALSEODATA_API_KEY" => nil }
    saved = values.keys.to_h { |key| [key, ENV[key]] }
    values.each { |key, value| ENV[key] = value }
    @site.update!(rank_location_verified_at: Time.current, rank_location_name: "Bath, England, United Kingdom",
      rank_location_code: 123, rank_country_code: "GB")
    approval = Tracking::ProspectSearch.approval(@site).fetch("revision")
    get new_prospect_audit_path
    assert_select "input[value=dataforseo]:not([checked])"
    assert_select "label", text: /approve one billable DataForSEO search.*Bath/
    assert_no_enqueued_jobs(only: ProspectAuditProviderJob) do
      post prospect_audits_path, params: { prospect_audit: @target.merge(provider: "dataforseo", dataforseo_revision: "stale") }
      assert_response :unprocessable_entity
      with_site_fixture do
        perform_enqueued_jobs(only: ProspectAuditJob) { post prospect_audits_path, params: { prospect_audit: @target } }
      end
    end
    audit = @site.prospect_audits.sole
    assert_equal "off", audit.provider_status
    route = check_citations_prospect_audit_path(audit)
    get prospect_audit_path(audit)
    assert_select "#directory-checks input[name=citation_provider][value=dataforseo]"
    assert_select "#directory-checks input[name=approved]:not([checked])"
    params = { public_address: "1 Fixture Street Bath", public_phone: "01225 123456",
      citation_provider: "dataforseo", dataforseo_revision: approval }
    assert_no_enqueued_jobs(only: ProspectAuditCitationJob) { post route, params: params }
    assert_empty @site.source_snapshots

    post prospect_audits_path, params: { prospect_audit: @target.merge(provider: "dataforseo", dataforseo_revision: approval) }
    post route, params: params.merge(approved: "1")
    requests = []
    transport = Class.new(Net::HTTP) do
      define_method(:start) { |&block| block.call(self) }
      define_method(:request) do |req, &receive|
        fields = JSON.parse(req.body).sole
        requests << [address, req.path, fields]
        items = if fields["keyword"] == "garden design"
          [{ "type" => "organic", "rank_group" => 2, "url" => "https://www.garden.example/service" }]
        else
          %w[https://yell.com/biz/current https://yell.com/biz/old https://yelp.co.uk/biz/candidate].map do |url|
            { "type" => "organic", "url" => url }
          end
        end
        reply = Net::HTTPOK.new("1.1", "200", "OK")
        reply.define_singleton_method(:read_body) do |&block|
          block.call(JSON.generate("status_code" => 20000, "tasks" => [
            { "status_code" => 20000, "data" => fields,
              "result" => [fields.slice("keyword", "location_code", "language_code").merge("items" => items)] }
          ]))
        end
        receive.call(reply)
      end
    end
    reader = Class.new do
      def initialize(url) = @url = url
      def call
        return if @url.host != "yell.com"

        { "page" => @url.to_s, "records" => [
          { "name" => "Garden Studio", "address" => "1 Fixture Street Bath",
            "phone" => @url.path.end_with?("/old") ? "01225 999999" : "01225 123456" }
        ] }
      end
    end
    stub_const(Net, :HTTP, transport) do
      stub_const(SiteAudits, :ProspectDirectoryReader, reader) do
        2.times { ProspectAuditProviderJob.perform_now(audit.id) }
        2.times { ProspectAuditCitationJob.perform_now(audit.id) }
      end
    end
    assert_equal %w[garden\ design Garden\ Studio], requests.map { |request| request.last.fetch("keyword") }
    requests.each do |host, path, fields|
      assert_equal ["api.dataforseo.com", "/v3/serp/google/organic/live/advanced"], [host, path]
      assert_equal [123, 10, false], fields.values_at("location_code", "depth", "load_async_ai_overview")
    end
    assert_equal 2, @site.source_snapshots.where(provider: Tracking::ProspectSearch::PROVIDER).count
    assert Tracking::DataForSeoBudget.daily_full?(Time.current)
    assert_equal ["complete", "complete"], audit.reload.values_at(:provider_status, :citation_status)
    assert_empty audit.citation_inputs
    refute_match(/01225|Fixture Street|\/biz\/old/, audit.citation_report.to_json)
    get prospect_audit_path(audit)
    assert_select "li", text: /garden design.*Position 2/
    assert_select "li", text: /yell.com.*2 verified listings.*Phone mismatch.*Duplicate listings/
    assert_select "li", text: /yelp.co.uk.*identity unverified/
    assert_select "li", text: /Missing listing/, count: 0
  ensure
    saved&.each { |key, value| ENV[key] = value }
  end

  private

  def with_citation_environment
    values = { "LOCALSEODATA_API_KEY" => "sk_test_fixture", "LOCALSEODATA_SITE_ID" => @site.id.to_s,
      "LOCALSEODATA_SITE_HOST" => @site.host, "LOCALSEODATA_ALLOWED_TASKS" => "P1,P1_CITATIONS" }
    saved = values.keys.to_h { |key| [key, ENV[key]] }
    values.each { |key, value| ENV[key] = value }
    yield
  ensure
    saved.each { |key, value| ENV[key] = value }
  end

  def with_site_fixture
    calls = []
    fetcher = Object.new
    fetcher.define_singleton_method(:get) do |uri, robots: false|
      calls << uri.path
      body = if robots
        "User-agent: *\nAllow: /"
      elsif uri.path == "/"
        '<p>Discarded body fixture</p>' + %w[a b c d e f].map { |slug| %(<a href="/#{slug}">Link</a>) }.join
      else
        "<title>A page</title><h1>A page</h1>"
      end
      SiteAudits::Fetcher::Response.new(200, nil, "text/html", "", body)
    end

    factory = Class.new(SiteAudits::Crawler) do
      define_method(:initialize) { |**kwargs| super(**kwargs, fetcher: fetcher, sleeper: ->(_) {}) }
    end
    stub_const(SiteAudits, :Crawler, factory) { yield calls }
  end
end
