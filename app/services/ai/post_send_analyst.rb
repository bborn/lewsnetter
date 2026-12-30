# frozen_string_literal: true

module AI
  # Generates a 3-paragraph post-send analysis (markdown) for a sent campaign.
  # In stub mode, returns a deterministic markdown summary built from the
  # campaign's own stats hash.
  class PostSendAnalyst < Base
    # The model writes each section; #call adds the headings.
    SECTIONS = {
      "what_worked" => "What worked",
      "what_didnt" => "What didn't",
      "what_to_try_next" => "What to try next"
    }.freeze

    UNTRACKED_ENGAGEMENT = "Opens and clicks were not tracked for this plain-text campaign."

    # The shape the model answers in (structured output).
    class AnalysisSchema < Schematist::Schema
      string :what_worked, description: "2-4 sentences of markdown, no heading"
      string :what_didnt, description: "2-4 sentences of markdown, no heading"
      string :what_to_try_next, description: "2-4 sentences of markdown, no heading"
    end

    def initialize(campaign:)
      super()
      @campaign = campaign
    end

    # Why there is no analysis, in words for the person. Nil when there is one.
    attr_reader :problem

    # Returns a markdown String.
    def call
      return stub_markdown if stub_mode?
      return stub_markdown unless @campaign
      if (@problem = access.refusal)
        return @problem
      end

      parsed = ask_llm(system: system_prompt, user: user_prompt, schema: AnalysisSchema)
      return stub_markdown unless parsed.is_a?(Hash)

      sections = SECTIONS.map { |key, heading| [heading, parsed[key].to_s.strip] }
      return stub_markdown if sections.any? { |_, text| text.blank? }

      sections.map { |heading, text| "## #{heading}\n\n#{text}\n" }.join("\n")
    rescue Access::Failed => e
      @problem = e.message
    rescue => e
      Rails.logger.warn("[AI::PostSendAnalyst] #{e.class}: #{e.message}")
      stub_markdown
    end

    private

    def team = @campaign&.team

    def system_prompt
      <<~PROMPT
        You are an email marketing analyst. Read this campaign's stats and
        copy, compare against the team's historical baseline, and write a
        three-part postmortem: what worked, what didn't, and what to try next.

        Keep each section to 2-4 sentences. Be specific — cite the actual
        open/click/bounce/complaint rates when measured. If data is missing or zero, say so
        plainly rather than making up numbers.

        `opened`, `clicked` and `clicks_total` are human engagement. The
        `*_automated` and `*_raw` keys include link scanners and Apple Mail
        Privacy Protection prefetches; never quote those as engagement.
      PROMPT
    end

    def user_prompt
      # Numbers only: stats also holds send errors, which name subscribers.
      current_stats = stats.select { |_, value| value.is_a?(Numeric) }.inspect
      current_stats += "\n#{UNTRACKED_ENGAGEMENT} Do not infer engagement rates." if @campaign.plain_text_only?

      <<~PROMPT
        Campaign: #{@campaign.subject.inspect}
        Sent at: #{@campaign.sent_at}
        Stats: #{current_stats}
        Historical baseline (team avg over last 10 campaigns): #{baseline.inspect}

        Subject: #{@campaign.subject}
        Preheader: #{@campaign.preheader}
        Body excerpt:
        #{body_excerpt}
      PROMPT
    end

    def body_excerpt
      return EmailBlocks.plain_text(@campaign.body_blocks)[0, 800] if @campaign.body_blocks?
      return @campaign.body_markdown.strip[0, 800] if @campaign.markdown_body?

      mjml = @campaign.body_mjml.presence || @campaign.email_template&.mjml_body
      mjml.to_s.gsub(/<[^>]+>/, " ").squish[0, 800]
    end

    def stats
      # Guard so stub_markdown — which `call` falls back to when @campaign is
      # nil — doesn't recrash here and defeat its own nil-guard.
      return {} unless @campaign
      # Engagement (opened/clicked/bounced/complained) is NOT stored on the
      # campaign's `stats` column — that's send-side only (sent/failed/…). Merge
      # in the per-recipient delivery_stats so both the LLM prompt and the stub
      # summary report real open/click/bounce numbers instead of zeros.
      send_side = (@campaign.stats || {}).to_h.stringify_keys
      # Add only the engagement metrics (not sent/failed — the send-side counts
      # stay authoritative for the recipient total).
      engagement = engagement_stats.slice(
        "delivered", "opened", "opened_automated", "opened_raw",
        "clicked", "clicked_automated", "clicked_raw", "clicks_total", "clicks_total_raw",
        "bounced", "complained", "unsubscribed"
      )
      combined = send_side.merge(engagement)
      return combined unless @campaign.plain_text_only?

      combined.except("opens", "clicks", "opened", "opened_automated", "opened_raw",
        "clicked", "clicked_automated", "clicked_raw", "clicks_total", "clicks_total_raw")
    end

    def engagement_stats
      @campaign.delivery_stats.stringify_keys
    rescue => e
      Rails.logger.warn("[AI::PostSendAnalyst] delivery_stats failed: #{e.class}: #{e.message}")
      {}
    end

    def baseline
      prior = @campaign.team.campaigns
        .where(status: "sent")
        .where.not(id: @campaign.id)
        .order(sent_at: :desc, id: :desc)
        .limit(10)
        .map { |campaign| historical_stats(campaign) }
      return {} if prior.empty?
      keys = prior.flat_map(&:keys).uniq
      keys.each_with_object({}) do |k, acc|
        # Some stats values are non-numeric (e.g. `errors` is an Array). Only
        # average the numeric ones — calling `.to_f` on an Array raises, and the
        # rescue in `call` silently turned that into stub-mode output.
        values = prior.map { |row| row[k] }.grep(Numeric)
        acc[k] = (values.sum.to_f / values.size).round(2) if values.any?
      end
    end

    def historical_stats(campaign)
      stats = campaign.stats.to_h.stringify_keys
      sent = stats["sent"]
      return stats unless sent.is_a?(Numeric) && sent.positive? && !campaign.plain_text_only?

      engagement = campaign.delivery_stats
      stats.merge(
        "open_rate_pct" => 100.0 * engagement.fetch(:opened) / sent,
        "click_rate_pct" => 100.0 * engagement.fetch(:clicked) / sent
      )
    end

    def stub_markdown
      s = stats
      sent = s["sent"] || 0
      bounces = s["bounced"] || 0
      complaints = s["complained"] || 0

      bounce_rate = percent(bounces, sent)
      complaint_rate = percent(complaints, sent)

      subject = @campaign&.subject.to_s.presence || "(no subject)"
      sent_at = @campaign&.sent_at&.to_fs(:long) || "an unknown time"

      # Only blame a missing key when the LLM genuinely isn't configured. When
      # it IS configured, this fallback means the AI call failed for some other
      # reason — don't send the author chasing an API key that's already set.
      note = if access.usable?
        "*Automated summary — the AI postmortem couldn't be generated this time, so here are the numbers directly.*"
      else
        "*Stub-mode analysis — set `ANTHROPIC_API_KEY` for a real LLM postmortem.*"
      end

      if @campaign&.plain_text_only?
        engagement_summary = UNTRACKED_ENGAGEMENT
        next_steps = "Compare bounces and complaints with earlier sends and invite readers to reply directly."
      else
        open_rate = percent(s["opened"], sent)
        click_rate = percent(s["clicked"], sent)
        engagement_summary = <<~TEXT.chomp
          Open rate landed at **#{open_rate}%** and click-through at **#{click_rate}%**.
          Those numbers tell us the inbox placement was solid enough for opens to
          register, and a subset of the audience cared enough to click through.
        TEXT
        next_steps = <<~TEXT.chomp
          Try a tighter segment for the next send — narrowing to recently engaged
          subscribers usually lifts open rate 2-4 points. Also consider A/B
          testing two subject lines on a 10% slice before committing to the full
          audience. Keep the cadence consistent so the inbox providers learn your
          sending pattern.
        TEXT
      end

      <<~MARKDOWN
        #{note}

        ## What worked

        Campaign **#{subject}** went out at #{sent_at} to #{sent} recipients.
        #{engagement_summary}

        ## What didn't

        Bounce rate was **#{bounce_rate}%** and complaint rate **#{complaint_rate}%**.
        If either is climbing relative to your last few campaigns, suppression
        hygiene is the first place to look — old addresses, role accounts, and
        subscribers who haven't engaged in 90+ days drag deliverability down for
        everyone else on the list.

        ## What to try next

        #{next_steps}
      MARKDOWN
    end

    def percent(num, denom)
      return 0.0 if denom.to_f.zero?
      ((num.to_f / denom.to_f) * 100).round(2)
    end
  end
end
