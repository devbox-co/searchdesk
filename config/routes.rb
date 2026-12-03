Rails.application.routes.draw do
  get "up", to: "rails/health#show", as: :rails_health_check
  root "overviews#show"
  get "privacy", to: "public_pages#privacy", as: :privacy_policy
  get "dashboard", to: "overviews#show", as: :dashboard
  get "seo-workflows", to: "seo_workflows#overview", as: :seo_workflow_overview
  get "schedules", to: "schedules#show", as: :schedules
  get "rankings", to: "dashboard#index", as: :rankings
  get "seo-tools", to: "seo_tools#index", as: :seo_tools
  get "reports", to: "reports#show", as: :reports
  get "local-presence", to: "local_presence#show", as: :local_presence
  get "local-presence/reviews", to: "local_presence#reviews", as: :local_reviews
  get "local-presence/business-profile", to: "local_presence#profile", as: :local_business_profile
  get "visibility/maps", to: "visibility#maps", as: :visibility_maps
  get "visibility/ai", to: "visibility#ai", as: :visibility_ai
  get "visibility/local-services-ads", to: "visibility#local_services_ads", as: :visibility_local_services_ads
  get "visibility/competitors", to: "visibility#competitors", as: :visibility_competitors
  get "website/content", to: "website#content", as: :website_content
  get "signup", to: "registrations#new"
  post "signup", to: "registrations#create"
  get "login", to: "sessions#new"
  post "login", to: "sessions#create"
  delete "logout", to: "sessions#destroy"
  get "onboarding", to: "onboarding#new"
  post "onboarding", to: "onboarding#create"
  get "onboarding/setup", to: "onboarding#show", as: :setup_guide
  patch "onboarding/setup", to: "onboarding#finish"
  post "sites/:id/select", to: "sites#select", as: :select_site
  resource :email_verification, only: %i[new create]
  get "email_verification/:token", to: "email_verifications#show", as: :verify_email
  post "email_verification/:token", to: "email_verifications#confirm"
  resources :workspace_members, only: %i[index create update destroy]
  resources :password_resets, only: %i[new create edit update], param: :token
  resources :keywords, only: %i[new create show update] do
    patch :preferred_page, on: :member
    resources :rank_imports, only: %i[new create]
  end
  resource :site_audit, only: %i[show create] do
    patch :schedule
  end
  get "maps/:id/street.png", to: "street_maps#show", as: :street_map, constraints: { id: /\d+/ }, format: false
  resources :source_snapshots, only: %i[index show] do
    get :geogrid, on: :member
  end
  resources :prospect_audits, only: %i[index new create show] do
    post :check_citations, on: :member
    post :preview_maps, on: :member
    post :request_maps, on: :member
    post :preview_ai_visibility, on: :member
    post :request_ai_visibility, on: :member
  end
  resources :project_tasks, only: %i[index show update]
  resources :seo_workflows, only: [:index, :show] do
    get "competitor_capture/:capture_id", action: :competitor_capture, on: :collection, as: :competitor_capture
    get :competitor_reviews, on: :collection
    get :competitor_ads, on: :collection
    get "competitor_ad_capture/:capture_id", action: :competitor_ad_capture, on: :collection, as: :competitor_ad_capture
    patch :save_competitor_ads_target, on: :collection
    post :recover_competitor_ads, on: :collection
    post "competitor_capture/:capture_id/reviews/preview", action: :preview_competitor_reviews, on: :collection, as: :preview_competitor_reviews
    post "competitor_capture/:capture_id/reviews", action: :request_competitor_reviews, on: :collection, as: :request_competitor_reviews
    get :setup, on: :collection
    get :citation_checklist, on: :collection
    post :mark_citation_fix, on: :collection
    get :evidence_preview, on: :collection
    get "profile_edits/:approval_id", action: :profile_edit, on: :collection, as: :profile_edit
    post :approve_profile_edit, on: :collection
    post :recover_competitor_evidence, on: :collection
    post :recover_local_services_evidence, on: :collection
    get "local_services_capture/:capture_id", action: :local_services_capture, on: :collection, as: :local_services_capture
    post :sample_ai_visibility, on: :collection
    patch :update_m5_brand_aliases, on: :collection
    patch :approve_ai_visibility_schedule, on: :collection
    patch :pause_ai_visibility_schedule, on: :collection
    post :compare_landing_pages, on: :collection
    patch :recurring_maps_scan, on: :collection
    patch :pause_recurring_maps_scan, on: :collection
    patch :maps_visibility_alerts, on: :collection
    post :request_maps_scan, on: :collection
    post :import_maps_grid, on: :collection
    post :run, on: :collection
    post :schedule, on: :collection
    post :import_evidence, on: :collection
    get :business_profile_json, on: :collection
    post :preview_business_profile_json, on: :collection
    post :save_business_profile_json, on: :collection
    get :citation_csv, on: :collection
    post :preview_citation_csv, on: :collection
    post :save_citation_csv, on: :collection
    get :export_evidence, on: :collection
    get :download_brain_vault, on: :collection
    get :download_brain_demo_vault, on: :collection
    get :brain_action_plan, on: :collection
    get :brain_refresh_queue, on: :collection
    patch :notifications, on: :collection
    patch :slack, on: :collection
    patch :rollup, on: :collection
    post :open_rollup_location, on: :collection
    patch :review, on: :member
    patch :update_business_profile_post, on: :member
    patch :update_review_reply, on: :member
    patch :refresh_draft, on: :member
    post :publish, on: :member
    patch :record_delivery, on: :member
    post :preview_delivery, on: :member
    patch :confirm_delivery, on: :member
    delete :cancel_delivery, on: :member
  end
  resources :project_imports, only: %i[new create]
  resources :competing_pages, only: %i[index show update] do
    post :recommendation, on: :member
    post :listing_check, on: :member
    post :article_check, on: :member
  end
  resources :actions, only: %i[index update], controller: "keyword_actions"
  post "actions/:id/draft", to: "action_drafts#create", as: :action_draft
  get "actions/:id/draft", to: "action_drafts#show"
  patch "actions/:id/draft/choice", to: "action_drafts#update_choice", as: :action_draft_choice
  post "actions/:id/draft/link-check", to: "action_drafts#check_link", as: :action_draft_link_check
  resource :wording_setting, only: %i[show update]
  get "assistant", to: "assistants#show", as: :assistant
  post "assistant/questions", to: "assistants#ask", as: :assistant_questions
  get "assistant/runs/:id", to: "assistants#run", as: :assistant_run
  delete "assistant/runs/:id", to: "assistants#erase"
  delete "assistant/history", to: "assistants#clear", as: :assistant_history
  get "assistant/settings", to: "assistant_settings#show", as: :assistant_settings
  patch "assistant/settings/site", to: "assistant_settings#update", as: :assistant_site_settings
  patch "assistant/settings/connection", to: "assistant_settings#update_connection", as: :assistant_connection
  delete "assistant/settings/connection", to: "assistant_settings#disconnect"
  post "assistant/settings/test", to: "assistant_settings#test_connection", as: :test_assistant_connection
  get "catalogue", to: "integrations#catalogue", as: :public_catalogue
  resources :integrations, only: %i[index show update]
  resource :search_console, only: %i[show update destroy], controller: "search_console" do
    patch :market
    post :authorize
    get :callback
    post :sync
  end
  resource :local_falcon_connection, only: %i[show update destroy] do
    post :authorize
    get :callback
    post :sync
  end
  resource :business_profile, only: %i[show update destroy], controller: "business_profile" do
    post :authorize
    get :callback
    post :draft_reply
    post :inspect_live
  end
  resource :analytics, only: %i[show update destroy], controller: "analytics" do
    post :authorize
    get :callback
    post :sync
  end
end
