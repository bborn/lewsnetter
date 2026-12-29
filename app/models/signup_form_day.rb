# How often a form was seen on one day (UTC). Only a number: nothing about who
# looked is kept. Sign-ups are counted from the signups themselves.
class SignupFormDay < ApplicationRecord
  # Somebody reloading all day shouldn't change the numbers much.
  COUNTED_PER_VISITOR = 20
  WITHIN = 1.day
  # Crawlers name themselves like bingbot/2.0 or GPTBot/1.2, or give a
  # +https:// page about themselves. A browser does neither.
  ROBOTS = Regexp.union(MachineTraffic::CLICK_SCANNER_PATTERN, %r{bot/\d}i, %r{\+https?://}i)

  belongs_to :signup_form

  class << self
    # Never stops a page: a view that can't be counted is lost.
    def saw(form, visitor:, user_agent:)
      return if user_agent.blank? || user_agent.match?(ROBOTS)
      return if Rails.cache.increment("signups/views/#{form.id}/#{scrambled(visitor)}", 1, expires_in: WITHIN).to_i > COUNTED_PER_VISITOR

      upsert({signup_form_id: form.id, day: Time.current.utc.to_date, views: 1},
        unique_by: %i[signup_form_id day], on_duplicate: Arel.sql("views = views + 1"))
    rescue => e
      Rails.logger.warn("[forms] a view of form=#{form.id} wasn't counted: #{e.class}: #{e.message}")
    end

    private

    # For counting reloads for a day. Without the app's secret nobody can tell
    # which address it was, and tomorrow it's another one.
    def scrambled(visitor) = OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "#{Time.current.utc.to_date}/#{visitor}")
  end
end
