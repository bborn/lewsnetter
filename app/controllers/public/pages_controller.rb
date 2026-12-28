# Public pricing and product-facts pages. Written to be read by people and by
# AI assistants alike: plain headings and tables, and numbers taken from the
# app itself (tool registry, billing config) so they can't drift.
class Public::PagesController < Public::ApplicationController
  include MarketingHost

  before_action :redirect_app_host_to_marketing

  def pricing
  end

  def facts
    @tools = Mcp::Tool::Loader.load_all
  end
end
