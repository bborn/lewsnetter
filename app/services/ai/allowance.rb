# frozen_string_literal: true

module AI
  # How much of the AI a team may use. There is no limit, and nothing here is
  # counted or shown, unless whoever runs the app sets one: for each team, for
  # all teams together (Llm::Configuration), or for one team
  # (teams.ai_monthly_limit, which wins over the one for each team).
  #
  # A team uses its monthly amount first. It starts again on the first of the
  # month, UTC. Then comes AI it bought, which stays until it is used and which
  # the limit for all teams doesn't stop.
  #
  # Every call to the model goes through #spend, so RubyLLM saves its cost with
  # the team. #settle turns each of those rows into one Spend, once.
  class Allowance
    MICROS = 1_000_000
    # What a request costs until a team has made some, and what a call counts
    # for when its cost isn't known. Two cents.
    TYPICAL_REQUEST = 20_000
    # How many typical requests a team's own average starts from.
    HEAD_START = 5
    LOW = 0.2
    # How far past its monthly amount a team may get before a running request
    # stops, and how far when it has no monthly amount.
    OVERRUN = 0.1
    OVERRUN_WITHOUT_AMOUNT = 10 * TYPICAL_REQUEST
    # A refund of the whole payment, whatever it was.
    WHOLE = 2**60
    # How long a call that was cut short waits for its own request to charge it.
    # Only that request knows how much of the reply arrived.
    ITS_OWN_REQUEST = 10.seconds

    class Mismatch < StandardError; end

    def initialize(team, config: Llm::Configuration.current, now: Time.current)
      @team = team
      @config = config
      @month = now.utc.to_date.beginning_of_month
    end

    def limited? = !amount.nil? || !amount_for_all.nil?

    # Why a new request may not start, in words for the person. Nil when it may.
    def refusal
      return unless limited?

      settle
      out_message unless left.positive?
    end

    # Runs a request, however many calls it takes, and charges the team. `id`
    # ties together the calls of one request that is run in parts. Yields the
    # AI::Request, for the text of a reply that streams.
    #
    # Without a limit the calls aren't tied to the team, so a limit set later
    # starts from nothing.
    def spend(name, id: SecureRandom.uuid)
      # A tool of the agent can ask the model itself. That is the same request.
      running = Request.current
      return yield(running) if running&.for?(@team)

      request = Request.new(id: id, team: @team)
      return yield(request) unless limited?

      begin
        request.run { RubyLLM.with_owner(@team) { RubyLLM.workflow(name, id: id) { yield request } } }
      ensure
        settle_quietly(request)
      end
    end

    # Whether what is running should stop, because the team is well past what it
    # had. A little past is fine.
    def overrun?
      return false unless limited?

      settle(Request.current)
      margin = amount&.positive? ? amount * OVERRUN : OVERRUN_WITHOUT_AMOUNT
      !left.positive? && @team.ai_spends.where(month: @month).sum(:over_micros) > margin
    end

    # Adds AI a team has bought, in dollars. `reference` names the payment, like
    # "stripe:pi_123". Calling it again for the same payment changes nothing.
    # Returns the Credit.
    def add(dollars, reference:)
      micros = self.class.micros(dollars)
      raise ArgumentError, "The amount must be more than 0, and an amount money can have" unless micros&.between?(1, WHOLE)
      raise ArgumentError, "Say which payment this is" if reference.blank?

      # What was used before the payment isn't paid from it.
      settle
      locked do
        credit = Credit.find_or_initialize_by(reference: reference) { |new| new.team = @team }
        # No amount: its refund came first.
        if credit.amount_micros.to_i.zero? && credit.team_id == @team.id
          credit.amount_micros = micros
          credit.take_back
          credit.save!
        end
        raise Mismatch, "#{reference} was already added, for another team or amount" unless credit.team_id == @team.id && credit.amount_micros == micros
        credit
      end
    end

    # Takes back what is left of one payment, after a refund or a dispute. What
    # was used stays used. `total` is how many dollars of its AI are paid back by
    # now, all refunds together; leave it out for the whole payment. A lower total
    # than last time gives AI back, when a dispute was won. Calling it again
    # changes nothing, and it may come before the payment. Returns the Credit.
    def take_back(reference:, total: nil)
      micros = total ? self.class.micros(total) : WHOLE
      raise ArgumentError, "The total can't be less than 0, or more than money can be" unless micros.between?(0, WHOLE)
      raise ArgumentError, "Say which payment this is" if reference.blank?

      # What was used before now is paid from it first.
      settle
      locked do
        credit = Credit.find_or_initialize_by(reference: reference) { |new| new.assign_attributes(team: @team, amount_micros: 0) }
        raise Mismatch, "#{reference} is another team's payment" unless credit.team_id == @team.id

        credit.refunded_micros = micros
        credit.take_back
        credit.save!
        credit
      end
    end

    # Charges the team for every call that hasn't been charged yet.
    def settle(request = nil)
      return unless limited?

      reached = []
      locked do
        usages = unsettled(request).to_a
        # The text that arrived is from the request's newest call.
        newest = usages.rindex { |usage| usage.workflow_id == request.id } if request
        usages.each_with_index { |usage, at| reached.concat(charge(usage, (request if at == newest))) }
      end
      # The higher of two marks passed at once.
      reached.group_by(&:first).each_value { |marks| tell(*marks.max_by(&:last)) }
    end

    # Bought and not used yet.
    def balance = @team.ai_credits.left

    # About how many requests this much AI is, at what the team's own cost so far.
    def requests_in(micros)
      count = [(micros / average_request).floor, 1].max
      # Two digits say enough for a guess.
      count.floor(2 - count.digits.size)
    end

    # What the page says: nil until 80% is used. `state` is "low" or "out".
    def notice
      return unless limited?

      rest = left
      return {state: "out", message: out_message, **links} unless rest.positive?
      return unless amount&.positive? && rest <= amount * LOW

      count = [(rest / average_request).floor, 1].max
      requests = "About #{count} AI #{"request".pluralize(count)} left"
      {state: "low", message: "#{requests}#{" this month" unless balance.positive?}. More on #{starts_again}.", **links}
    end

    # Where a team gets more, and where it saves a key of its own. Nil hides the
    # link.
    def more_url = (own_key_url if Pack.for_sale)

    def own_key_url = Rails.application.routes.url_helpers.account_team_ai_path(@team)

    # For the admin page.
    def summary
      return "No limit" unless limited?

      parts = [self.class.dollars(@team.ai_spends.where(month: @month).total) + " used this month"]
      parts << "#{self.class.dollars(amount)} a month" if amount
      parts << "#{self.class.dollars(balance)} bought and left" if @team.ai_credits.exists?
      parts.join(", ")
    end

    def self.micros(dollars) = dollars && (BigDecimal(dollars.to_s) * MICROS).round

    def self.dollars(micros) = ActiveSupport::NumberHelper.number_to_currency(micros / MICROS.to_f)

    private

    def links = {more: more_url, own_key: own_key_url}

    # In millionths of a dollar. Nil is no limit.
    def amount = self.class.micros(@team.ai_monthly_limit || @config.ai_monthly_limit_per_team)

    def amount_for_all = self.class.micros(@config.ai_monthly_limit_all_teams)

    def left = monthly_left(@month) + balance

    def monthly_left(month)
      [team_left(month), all_left(month)].compact.min
    end

    def team_left(month) = amount && [amount - @team.ai_spends.where(month: month).unbought, 0].max

    def all_left(month) = amount_for_all && [amount_for_all - Spend.where(month: month).unbought, 0].max

    # Rails starts a SQLite transaction by taking the write lock, so two of
    # these never overlap, in this process or another.
    def locked(&)
      Spend.transaction(requires_new: true) do
        Team.lock.where(id: @team.id).pick(:id)
        yield
      end
    end

    # A call is charged to the month it was made in, also when that is only
    # noticed in the next one.
    def unsettled(request)
      usages = RubyLLM::ActiveRecord::Usage.where(owner: @team, created_at: @month.prev_month.beginning_of_day..)
        .where.not(status: "pending").where.not(id: Spend.select(:usage_id)).order(:id)
      usages.where(status: "succeeded").or(usages.where(updated_at: ..ITS_OWN_REQUEST.ago)).or(usages.where(workflow_id: request&.id || ""))
    end

    # Returns the marks this call took a monthly amount past.
    def charge(usage, request)
      cost = [cost_of(usage), cost_of_unfinished(usage, request)].max
      month = usage.created_at.utc.to_date.beginning_of_month
      before = {team: team_left(month), all: all_left(month)}

      monthly = [cost, *before.values.compact].min
      bought = use_bought(cost - monthly, usage.created_at)
      Spend.create!(team: @team, usage_id: usage.id, request: usage.workflow_id, month: month,
        monthly_micros: monthly, bought_micros: bought, over_micros: cost - monthly - bought)

      {team: amount, all: amount_for_all}.filter_map do |whose, limit|
        next unless month == @month && limit&.positive?
        used, now = limit - before[whose], limit - ((whose == :team) ? team_left(month) : all_left(month))
        mark = [100, 80].find { |percent| used * 100 < limit * percent && now * 100 >= limit * percent }
        [whose, mark] if mark
      end
    end

    # Pays up to `cost` from what the team had bought by then, oldest payment
    # first. Returns how much it paid.
    def use_bought(cost, at)
      rest = cost
      return 0 if rest.zero?

      @team.ai_credits.with_some_left.where(created_at: ..at).order(:id).each do |credit|
        part = [credit.left, rest].min
        credit.update!(used_micros: credit.used_micros + part)
        rest -= part
        break if rest.zero?
      end
      cost - rest
    end

    def cost_of(usage)
      return self.class.micros(usage.total_cost) if usage.total_cost
      return TYPICAL_REQUEST unless usage.usage_available?
      return 0 if usage.tokens.to_h.values.grep(Numeric).sum.zero?

      # A model with no known price counts at the price of the usual one.
      price(usage.tokens, @config.default_model) || TYPICAL_REQUEST
    end

    # The provider says how long a reply was at its end. One that was stopped,
    # or that broke off, says next to nothing, so it counts for at least the
    # text that arrived.
    def cost_of_unfinished(usage, request)
      return 0 if request.nil? || request.tokens_heard.zero?

      tokens = usage.tokens
      tokens = RubyLLM::Tokens.new(input: tokens.input, cache_read: tokens.cache_read, cache_write: tokens.cache_write, output: [tokens.output.to_i, request.tokens_heard].max)
      price(tokens, usage.model) || price(tokens, @config.default_model) || 0
    end

    def price(tokens, model)
      self.class.micros(RubyLLM::Cost.new(tokens: tokens, model: RubyLLM.models.find(model)).total)
    rescue RubyLLM::ModelNotFoundError
      nil
    end

    def average_request
      recent = @team.ai_spends.where(month: @month.prev_month..)
      (TYPICAL_REQUEST * HEAD_START + recent.total) / (HEAD_START + recent.distinct.count(:request)).to_f
    end

    def out_message
      return "Your team has no AI left to use." if amount&.zero?
      return "AI is off for everyone for now. It's back on #{starts_again}." if team_left(@month) != 0
      "Your team has used this month's AI. It's back on #{starts_again}."
    end

    def starts_again = @month.next_month.strftime("%B %-d")

    def tell(whose, percent)
      return if @config.ai_limit_notes_to.blank?

      AILimitMailer.reached(percent, (whose == :team) ? @team : nil, @config.ai_limit_notes_to).deliver_later
    end

    # After a request the person has their answer, and it stays theirs. The next
    # check charges for what this one couldn't.
    def settle_quietly(request)
      settle(request)
    rescue => e
      Rails.logger.error("[ai] couldn't charge team #{@team.id}: #{e.class}: #{e.message}")
      Sentry.capture_exception(e)
    end
  end
end
