# frozen_string_literal: true

module EmailBlocks
  # What the brand kit page in the browser starts with.
  class BrandPage
    # `lock_version` is nil until the kit is saved for the first time.
    def self.kit(kit)
      kit.as_json(only: [:name, :logo_url, :logo_dark_url, :logo_width, :logo_tone, :look]).merge("lock_version" => (kit.lock_version if kit.persisted?))
    end

    def initialize(kit, routes:)
      @kit = kit
      @team = kit.team
      @routes = routes
    end

    def as_json(*)
      {
        kit: self.class.kit(@kit),
        teamName: @team.name,
        address: EmailBlocks.brand_for(@team)[:address],
        scheduled: @team.campaigns.scheduled.where.not(body_blocks: nil).count,
        maxImageBytes: Campaign::ASSET_MAX_BYTES,
        urls: {
          save: @routes.account_team_brand_path(@team),
          read: @routes.account_team_brand_readings_path(@team),
          upload: @routes.picture_account_team_brand_path(@team),
          address: @routes.account_team_email_sending_path(@team),
          back: @routes.account_team_campaigns_path(@team)
        }
      }
    end
  end
end
