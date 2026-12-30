# A form people use to add themselves to a team's list. Strangers see it at
# /f/<slug> (Signups::PagesController). What they send is a Signup.
#
# A form only ever adds people. It never sends a campaign, and the one email it
# causes asks an address to confirm (Signups::ConfirmationEmail).
#
# Every team has them, unless `teams.signup_forms_enabled` is off.
class SignupForm < ApplicationRecord
  STATUSES = %w[draft published closed].freeze
  # `closed_reason` when we closed it, not the owner.
  BOUNCES = "bounces"
  COMPLAINTS = "complaints"
  NO_LINK_HOST = "no_link_host"
  BOUNCES_ALLOWED = 5
  COMPLAINTS_ALLOWED = 1
  # "I didn't ask for this". The form stays open, but its admins hear about it.
  REFUSALS_WORTH_TELLING = 10
  # Its last confirmation emails.
  COUNTED_IN = 100
  # Without a confirmation email, for a team we don't know yet, over all its
  # forms. Above it people get the email after all.
  NEW_TEAM = 7.days
  NEW_TEAM_ADDED_PER_DAY = 30
  NO_SENDER = "The form has no sender address. Choose who the confirmation email is from."
  CONFIRMATION_STAYS = "Too many of this form's last #{COUNTED_IN} emails bounced or were marked as spam, so the confirmation email has to stay on for now."
  MAX_QUESTIONS = 10
  MAX_TAGS = 10

  # No vowels, so no words, and nothing that looks like something else.
  SLUG_LETTERS = "23456789bcdfghjkmnpqrstvwxyz".chars.freeze
  SLUG_NUMBERS = SLUG_LETTERS.size**4
  # Shares no factor with SLUG_NUMBERS, so every id gets an ending of its own.
  SLUG_STEP = 368_297

  # An address that can go into a page as it is.
  REDIRECT = %r{\Ahttps://[^\s"'<>\\]+\z}
  MERGE_TAG = /\{[{%]/

  belongs_to :team
  belongs_to :sender_address, optional: true
  # Starts when somebody confirms.
  belongs_to :sequence, optional: true
  has_many :signups, dependent: :delete_all
  has_many :days, class_name: "SignupFormDay", dependent: :delete_all

  scope :published, -> { where(status: "published") }

  normalizes :name, :headline, :button_label, :confirmation_subject, :confirmation_button, :thanks_heading, with: ->(text) { text.squish }
  normalizes :public_name, with: ->(text) { text.squish.presence }
  normalizes :intro, :consent_line, :confirmation_message, :thanks_message, :redirect_url, with: ->(text) { text.strip.presence }

  before_validation :fill_in_wording
  before_validation { self.extra_fields = Question.tidy(extra_fields) || extra_fields }
  before_validation { self.tags = Array(tags).map { it.to_s.squish }.reject(&:empty?).uniq }
  after_create { update_columns(slug: self.class.slug_for(name, id)) }

  validates :status, inclusion: {in: STATUSES}
  validates :name, :headline, :confirmation_subject, :thanks_heading, presence: true, length: {maximum: 120}
  validates :public_name, length: {maximum: 60}
  validates :button_label, :confirmation_button, presence: true, length: {maximum: 40}
  validates :consent_line, :confirmation_message, presence: true, length: {maximum: 500}
  validates :intro, :thanks_message, length: {maximum: 1000}
  validates :sender_address, scope: true
  validates :sequence, scope: true
  validate :words_have_no_merge_tags
  validate :email_has_no_links
  validate :redirect_must_be_a_web_page, if: -> { redirect_url.present? }
  validate :questions_must_make_sense
  validate :tags_must_make_sense
  validate :ready_to_publish, if: -> { published? && (status_changed? || sender_address_id_changed? || (sequence_id && sequence_id_changed?)) }

  STATUSES.each { |name| define_method("#{name}?") { status == name } }

  class << self
    # "sunday-notes-4k9q". The ending is made from the id, and ids are never
    # used twice, so a slug never comes back for another form.
    def slug_for(name, id)
      times, rest = id.divmod(SLUG_NUMBERS)
      ending = in_slug_letters(rest * SLUG_STEP % SLUG_NUMBERS).rjust(4, SLUG_LETTERS.first)
      ending += in_slug_letters(times) if times.positive?
      "#{name.parameterize.first(40).delete_suffix("-").presence || "form"}-#{ending}"
    end

    private

    def in_slug_letters(number)
      number.digits(SLUG_LETTERS.size).reverse.map { SLUG_LETTERS[it] }.join
    end
  end

  def valid_sender_addresses = team.sender_addresses

  def valid_sequences = team.sequences.where(trigger_type: "form")

  # The sender, when it's the team's own. The checks run together with
  # validation and name the address, so they never look at another team's.
  def sender = (sender_address if sender_address&.team_id == team_id)

  # The same for the sequence.
  def welcome = (sequence if sequence&.team_id == team_id)

  # Takes sign-ups now.
  def open? = published? && team.signup_forms_enabled? && address_problem.nil?

  # Also with the confirmation off, when the app has lost its check for bots.
  def asks_everybody? = confirmation_required? || Signups::BotCheck.missing?

  # Somebody who signs up now is added without a confirmation email. Counts
  # saved rows, so it says nothing about any address.
  def adds_at_once?
    return false if asks_everybody?

    !new_team? || team.signups.where(state: "added", created_at: 1.day.ago..).count < NEW_TEAM_ADDED_PER_DAY
  end

  # Who the pages and the email are from.
  def brand_name = team.brand_kit&.name || team.name

  def url = "https://#{host}/f/#{slug}"

  # The team's link host, unless that is another team's by now.
  def host
    host = UnsubscribeUrlHelper.host_for(team: team)
    return host unless LinkHost.exists?(team_id: team_id, host: host, duplicate: true)

    team.customer_host || UnsubscribeUrlHelper.host_for(team: nil)
  end

  # What it asks besides the email address and the first name.
  def questions = (Question.tidy(extra_fields) || []).map { Question.new(it) }

  # The exact words a visitor sees, saved with each sign-up. A checkbox can be
  # part of what they agree to.
  def wording
    {headline: headline, intro: intro, button: button_label, consent: consent_line, questions: questions.map(&:label).presence}.compact.stringify_keys
  end

  # What it needs before it can go on the web. `problem` is nil when it's done.
  def publish_checks
    [
      {about: :sending, done: "Amazon SES is connected and can email anyone", problem: sending_problem},
      {about: :sender, done: "#{sender&.email} is verified", problem: sender_problem},
      ({about: :address, done: "It's on your own web address, #{host}", problem: address_problem} if needs_own_address?),
      ({about: :sequence, done: "The sequence \"#{welcome.name}\" is on", problem: sequence_problem} if welcome),
      *web_address_problems.map { {about: :words, problem: it} }
    ].compact
  end

  def publish_problems = publish_checks.filter_map { it[:problem] }

  # A page a customer makes mustn't be on the host where people sign in. With
  # CUSTOMER_DOMAIN every team has another one. Without ALLOWED_HOSTS the install
  # doesn't tell its hosts apart, which is how people run it for themselves.
  def needs_own_address? = AllowedHosts.on? && AllowedHosts.customer_domain.nil?

  # The team took its link host away while the form was on the web.
  def close_without_address! = (close_by_itself(NO_LINK_HOST) if published? && address_problem)

  # What to do before the page can be on the web, nil when it has its place.
  def address_problem
    return unless needs_own_address? && host == UnsubscribeUrlHelper.host_for(team: nil)

    "The page needs a web address of your own, like email.example.com. Add it as your link host."
  end

  # Not once somebody has signed up: it holds what they agreed to.
  def deletable? = !published? && signups.none?

  # The confirmation email goes to whatever address a stranger types, so a web
  # address must not get into it through the words around the owner's own
  # (email_has_no_links) either. These can change while the form is published,
  # so they're checked again for every email.
  def web_address_problems
    brand = EmailBlocks.brand_for(team)
    own = own_domains
    found = {
      (team.brand_kit&.name ? "The name in your brand kit" : "Your team name") => web_addresses(brand[:name]) - own,
      "Your postal address" => web_addresses(brand[:address]),
      "The sender's name" => web_addresses(sender&.name) - own
    }
    # An email address always has a domain in it, so only what comes before the @ counts.
    {"The sender's address" => sender&.email, "The reply-to address" => sender&.reply_to}.each do |what, address|
      found[what] = [address].grep(%r{\A[^@]*(?://|www\.)}i)
    end
    found.reject { |_, addresses| addresses.empty? }.map do |what, addresses|
      "#{what} has a web address in it (#{addresses.join(", ")}). The confirmation email goes to any address people type, so it can't have one."
    end
  end

  def publish! = update!(status: "published", closed_reason: nil, published_at: Time.current)

  def close!(reason = nil) = update!(status: "closed", closed_reason: reason)

  # Has it, or its team, had as many tries as it may? Counts saved rows, so it
  # says nothing about any address.
  def full? = !limit_reached.nil?

  # Once a day for a team, however many people are turned away.
  def tell_admins_it_is_full
    reason = limit_reached
    log(reason) if reason && Rails.cache.write("signup_form/#{id}/#{reason}", true, unless_exist: true, expires_in: 1.hour)
    return if team.signup_limit_told_at&.after?(1.day.ago)

    told = Team.where(id: team_id, signup_limit_told_at: team.signup_limit_told_at).update_all(signup_limit_told_at: Time.current)
    tell_admins(:full) if told == 1
  end

  # A sign-up is waiting for an email that can't go out until they fix this.
  def tell_admins_what_to_fix
    problems = web_address_problems
    once_a_day(:not_sending_told_at) { tell_admins(:not_sending, problems) } if problems.any?
  end

  # Somebody may be typing in other people's addresses.
  def tell_admins_about_refusals
    return unless published? && last_emails.pluck(:block_reason).count(Signups::Refusal::REASON) >= REFUSALS_WORTH_TELLING

    once_a_day(:refusals_told_at) { tell_admins(:many_refusals) }
  end

  # Addresses that don't exist, and people who report the email as spam, hurt
  # the team's name with Amazon, which can stop all of its email. So a form that
  # keeps collecting them closes itself. One without a confirmation email gets
  # that back instead, and can stay open.
  def close_if_unwanted!
    return unless published?

    if !confirmation_required? && (reason = too_many(all_emails))
      confirm_again(reason)
    elsif (reason = too_many(last_emails.where.not(state: "added")))
      close_by_itself(reason)
    end
  end

  # Whether people have to confirm. Only a person changes this, in the web app.
  def confirm!(required)
    errors.add(:base, came_back_too_often? ? CONFIRMATION_STAYS : "The confirmation email can't be turned off here.") if !required && !confirmation_can_be_off?
    raise ActiveRecord::RecordInvalid, self if errors.any?

    update!(confirmation_required: required)
  end

  # Counts over closing and publishing again, or that would be the way around it.
  def confirmation_can_be_off? = !Signups::BotCheck.missing? && !came_back_too_often?

  def came_back_too_often? = !too_many(all_emails).nil?

  private

  # Young, or never had an email arrive anywhere.
  def new_team?
    team.created_at > NEW_TEAM.ago || Delivery.delivered.joins(:campaign).where(campaigns: {team_id: team_id}).none?
  end

  def limit_reached
    if signups.where(created_at: 1.hour.ago..).count >= (team.signups_per_form_hour || Signup::PER_FORM_HOUR)
      "form_limit_an_hour"
    elsif team.signups.where(created_at: 1.day.ago..).count >= (team.signups_per_day || Signup::PER_TEAM_DAY)
      "team_limit_a_day"
    end
  end

  # The first email somebody gets counts here when they never got one to confirm.
  # SesSender notes it on their sign-up.
  def too_many(emails)
    recent = emails.pluck(:confirmation_bounced_at, :complained_at)
    if recent.count(&:last) > COMPLAINTS_ALLOWED then COMPLAINTS
    elsif recent.count(&:first) > BOUNCES_ALLOWED then BOUNCES
    end
  end

  def confirm_again(reason)
    changed = SignupForm.where(id: id, confirmation_required: false).update_all(confirmation_required: true, updated_at: Time.current)
    return unless changed == 1

    log("confirmation_on_for_#{reason}")
    tell_admins(:confirmation_back_on, reason)
  end

  # For whoever runs the app: `grep "\[forms\]"` shows what needs a look.
  def log(reason) = Rails.logger.warn("[forms] team=#{team_id} form=#{id} reason=#{reason}")

  # Whole words, so "shop.example/a" and "shop.example.evil.biz" are never
  # taken for shop.example.
  def web_addresses(text)
    text.to_s.split(/[[:space:]]+/).grep(Signup::LINK).map { it.downcase.gsub(/\A[("']+|[)"',;:!?.]+\z/, "") }
  end

  # A team called "Shop.example" can use its name when the domain is its own.
  # DNS has to say so: having an address at gmail.com doesn't make it theirs.
  def own_domains
    hosts = LinkHost.where(team_id: team_id, host: team.ses_configuration&.unsubscribe_host, duplicate: false).pluck(:host)
    Team::SesDomain.verified.where(team_id: team_id).pluck(:domain).map(&:downcase) + hosts
  end

  def all_emails = signups.where.not(confirmation_sent_at: nil).order(confirmation_sent_at: :desc).limit(COUNTED_IN)

  def last_emails = all_emails.where(confirmation_sent_at: published_at..)

  # However many jobs and requests find the same thing at once.
  def once_a_day(column)
    return if self[column]&.after?(1.day.ago)

    yield if SignupForm.where(:id => id, column => self[column]).update_all(column => Time.current) == 1
  end

  def close_by_itself(reason)
    closed = SignupForm.where(id: id, status: "published").update_all(status: "closed", closed_reason: reason, updated_at: Time.current)
    return unless closed == 1

    log("closed_for_#{reason}")
    tell_admins(:"closed_for_#{reason}")
  end

  def tell_admins(what, *details)
    team.memberships.where(platform_agent: [false, nil]).admins.filter_map(&:user).uniq.each do |user|
      SignupFormMailer.public_send(what, self, user, *details).deliver_later
    end
  end

  def sending_problem
    config = team.ses_configuration
    CampaignSendCheck.team_problem(team) ||
      ("Amazon SES is still in its sandbox, so it can't email people who sign up. Ask Amazon for production access." if config&.configured? && config.sandbox?)
  end

  def sender_problem
    if sender.nil?
      NO_SENDER
    elsif !sender.verified?
      "#{sender.email} isn't verified yet, so it can't send the confirmation email."
    end
  end

  # People sign up all the same, but nothing would be sent.
  def sequence_problem
    if !team.sequences_enabled?
      "Sequences are turned off for your team, so \"#{welcome.name}\" won't start."
    elsif !welcome.active?
      "The sequence \"#{welcome.name}\" isn't on."
    elsif welcome.steps.empty?
      "The sequence \"#{welcome.name}\" has no emails."
    end
  end

  def ready_to_publish
    publish_problems.each { errors.add(:base, it) }
  end

  def fill_in_wording
    self.button_label = button_label.presence || "Sign up"
    self.consent_line ||= "You'll get emails from #{team&.name}. You can unsubscribe from any of them."
    self.confirmation_subject = confirmation_subject.presence || "Please confirm your email"
    self.confirmation_message ||= "Press the button and you're on the list."
    self.confirmation_button = confirmation_button.presence || "Yes, add me"
    self.thanks_heading = thanks_heading.presence || "You're in."
  end

  # Nobody's details are filled in on these pages or in the email, so a tag
  # would show up as it was typed.
  def words_have_no_merge_tags
    %i[public_name headline intro button_label consent_line confirmation_subject confirmation_message confirmation_button thanks_heading thanks_message].each do |words|
      errors.add(words, "can't have merge tags like {{first_name}}") if self[words].to_s.match?(MERGE_TAG)
    end
  end

  # The confirmation email goes to whatever address a stranger types, so it has
  # one link, and it's ours.
  def email_has_no_links
    %i[public_name confirmation_subject confirmation_message confirmation_button].each do |words|
      errors.add(words, "can't have a web address in it. This email goes to any address people type") if self[words].to_s.match?(Signup::LINK)
    end
  end

  def redirect_must_be_a_web_page
    uri = URI.parse(redirect_url) if redirect_url.match?(REDIRECT) && redirect_url.length <= 2000
    return if uri.is_a?(URI::HTTPS) && uri.host.to_s.include?(".") && uri.userinfo.nil?
    errors.add(:redirect_url, "must be the address of a web page, starting https://")
  rescue URI::InvalidURIError
    errors.add(:redirect_url, "must be the address of a web page, starting https://")
  end

  def questions_must_make_sense
    if Question.tidy(extra_fields).nil?
      return errors.add(:base, "The questions must be a list, each with a key and a label, and maybe a kind, choices and required")
    end
    errors.add(:base, "A form can have at most #{MAX_QUESTIONS} questions") if questions.size > MAX_QUESTIONS
    errors.add(:base, "Two questions have the same key") if questions.uniq(&:key).size < questions.size
    questions.each.with_index(1) do |question, number|
      question.problems.each { errors.add(:base, "Question #{number}#{" (#{question.label.truncate(40)})" if question.label.present?} #{it}") }
    end
  end

  def tags_must_make_sense
    errors.add(:tags, "can be at most #{MAX_TAGS}") if tags.size > MAX_TAGS
    errors.add(:tags, "can be at most 50 characters each") if tags.any? { it.length > 50 }
  end
end
