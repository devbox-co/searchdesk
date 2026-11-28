class SeoToolsController < ApplicationController
  def index
    @query = params[:q].to_s.strip.truncate(120)
    no_store
  end
end
