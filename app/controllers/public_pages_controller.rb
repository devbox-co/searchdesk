class PublicPagesController < ApplicationController
  skip_before_action :require_authentication, :require_site
  layout "public_pages"

  def privacy
  end
end
