# Synthetic sequence data for eyeballing the sequences analytics pages in dev.
# No real subscribers: every address is seqdemo<n>@example.test.
#
#   bin/rails sequences:demo_seed                 # default shape
#   SCALE=0.2 bin/rails sequences:demo_seed       # smaller
#   TEAM_ID=1 bin/rails sequences:demo_seed       # attach to an existing team
#
# Dev/test only. Rows are bulk-inserted straight into the tables (no jobs, no
# sends, no callbacks), so it is fast even at five-figure enrollment counts.
namespace :sequences do
  desc "Seed prod-shaped synthetic sequences, enrollments, deliveries and open/click events (dev only)"
  task demo_seed: :environment do
    abort "Refusing to run in production" if Rails.env.production?
    Sequences::DemoSeed.new(scale: Float(ENV.fetch("SCALE", "1")), team_id: ENV["TEAM_ID"]).run
  end
end

module Sequences
  class DemoSeed
    NOW = Time.current.change(usec: 0)

    # delay: minutes. action: [trigger, exit?] marks a step whose action exits on goal/click.
    SPECS = [
      {
        name: "Welcome series", status: "active", event: "signed_up", enrollments: 4800, weeks: 26,
        goal_event: "connected_account", exit_segment: true,
        steps: [[0, "Welcome to Acme"], [1440, "Connect your first account"], [4320, "Three things people do first"],
          [7200, "Need a hand getting set up?"], [14400, "Last nudge: your trial ends soon"]],
        goal_actions: [1, 2, 3, 4], goal_rate: 0.17, drift: 0.55, skip: {2 => 0.12}
      },
      {
        name: "Trial nurture", status: "active", event: "trial_started", enrollments: 12400, weeks: 30,
        goal_event: "upgraded", exit_segment: true, finish_after_days: 7,
        steps: (1..21).map { |i| [(i == 1) ? 0 : 2880 + (i % 3) * 1440, "Trial tip ##{i}: #{["dashboards", "alerts", "teammates", "API keys", "exports", "billing"][i % 6]}"] },
        goal_actions: (2..21).to_a, goal_rate: 0.06, drift: -0.2, skip: {5 => 0.1, 9 => 0.2}
      },
      {
        name: "Reactivation", status: "active", event: "went_quiet", enrollments: 900, weeks: 16, reentry_days: 90,
        goal_event: nil,
        steps: [[0, "We miss you"]], goal_actions: [], goal_rate: 0, drift: 0.0
      },
      {
        name: "Win-back (paused)", status: "paused", event: "cancelled", enrollments: 600, weeks: 12,
        goal_event: "resubscribed",
        steps: [[0, "Sorry to see you go"], [10080, "What would bring you back?"], [20160, "A little something to come back to"], [43200, "Still here if you need us"]],
        goal_actions: [], goal_rate: 0, drift: 0.0
      },
      {
        name: "Onboarding for new plan", status: "draft", event: "plan_changed", enrollments: 0, weeks: 1,
        goal_event: "completed_setup",
        steps: [[0, "Your new plan is ready"], [2880, "Make the most of it"], [7200, "How is it going?"]],
        goal_actions: [], goal_rate: 0, drift: 0.0
      }
    ].freeze

    # Share of delivered emails that fetch the pixel from a machine (Apple MPP / scanners).
    MACHINE_OPEN_RATE = 0.42
    HUMAN_OPEN_RATE = 0.27
    HUMAN_CLICK_RATE = 0.045
    MACHINE_CLICK_RATE = 0.03

    def initialize(scale: 1.0, team_id: nil)
      @scale = scale
      @team_id = team_id
      @rng = Random.new(20261204)
      @msg = 0
    end

    def run
      team = find_or_create_team
      sender = team.sender_addresses.first || team.sender_addresses.create!(email: "hello@example.test", name: "Acme", verified: true, ses_status: "verified")
      pool = subscriber_pool(team, (14_000 * @scale).ceil.clamp(200, 20_000))

      SPECS.each do |spec|
        purge(team, spec[:name])
        seq = Sequence.create!(
          team: team, name: spec[:name], status: spec[:status], trigger_type: "event", trigger_event_name: spec[:event],
          goal_event_name: spec[:goal_event], reentry_days: spec[:reentry_days], sender_address: sender,
          finish_after_minutes: spec.fetch(:finish_after_days, 0) * 1440,
          exit_segment: (spec[:exit_segment] ? exit_segment(team) : nil)
        )
        steps = spec[:steps].each_with_index.map do |(delay, subject), i|
          attrs = {sequence: seq, position: i + 1, delay_minutes: delay, subject: subject, body_markdown: "Hello.", skipped_count: 0}
          attrs.update(action_trigger: "goal", action_exit: true) if spec[:goal_actions].include?(i)
          SequenceStep.create!(attrs)
        end
        n = (spec[:enrollments] * @scale).round
        @skips = Hash.new(0)
        simulate(seq, steps, spec, pool, n)
        steps.each_with_index { |st, i| st.update_column(:skipped_count, @skips[i]) if @skips[i].positive? }
        puts format("  %-28s %5d steps=%-2d enrollments=%d", seq.name, seq.id, steps.size, n)
      end
      puts "Team #{team.id} (#{team.name}); open /account/teams/#{team.obfuscated_id}/sequences" if team.respond_to?(:obfuscated_id)
    end

    private

    # destroy_all would delete deliveries one row at a time; at five figures
    # that takes minutes, so remove the demo rows with set-based deletes.
    def purge(team, name)
      seq_ids = Sequence.where(team: team, name: name).pluck(:id)
      return if seq_ids.empty?
      campaign_ids = SequenceStep.where(sequence_id: seq_ids).pluck(:campaign_id).compact
      delivery_ids = Delivery.where(campaign_id: campaign_ids).select(:id)
      OpenEvent.where(delivery_id: delivery_ids).delete_all
      ClickEvent.where(delivery_id: delivery_ids).delete_all
      Delivery.where(campaign_id: campaign_ids).delete_all
      SequenceEnrollment.where(sequence_id: seq_ids).delete_all
      Sequence.where(id: seq_ids).destroy_all
    end

    def find_or_create_team
      if @team_id
        team = Team.find(@team_id)
      else
        user = User.find_by(email: "qa@local.test") || User.create!(email: "qa@local.test", password: "password123", password_confirmation: "password123", first_name: "QA", last_name: "Tester").tap(&:create_default_team)
        team = user.teams.first
      end
      team.update!(sequences_enabled: true)
      team
    end

    def exit_segment(team)
      Segment.find_or_create_by!(team: team, name: "Churned accounts") { |s| s.definition = {"predicate" => "subscribed = 0"} }
    end

    def subscriber_pool(team, count)
      existing = team.subscribers.where("external_id LIKE 'seqdemo-%'").limit(count).pluck(:id)
      return existing if existing.size >= count
      rows = (existing.size...count).map do |i|
        {team_id: team.id, email: "seqdemo#{i}@example.test", name: "Demo #{i}", external_id: "seqdemo-#{i}", subscribed: true,
         created_at: NOW - 400.days, updated_at: NOW - 400.days, email_domain: "example.test"}
      end
      rows.each_slice(2000) { |slice| Subscriber.insert_all(slice) }
      team.subscribers.where("external_id LIKE 'seqdemo-%'").limit(count).pluck(:id)
    end

    def simulate(seq, steps, spec, pool, n)
      return if n.zero?
      enrollments = []
      deliveries = [] # [row, events]
      active_subs = Set.new # the unique-active index allows one active enrollment per subscriber
      weeks = spec[:weeks]
      n.times do |k|
        # Enrollment time: skewed so recent weeks are busier; goal probability drifts across cohorts.
        age_days = (weeks * 7) * (1 - Math.sqrt(@rng.rand))
        enrolled = NOW - (age_days * 86_400).to_i - @rng.rand(0..86_000)
        cohort_pos = 1 - age_days / (weeks * 7.0) # 0 = oldest, 1 = newest
        goal_p = (spec[:goal_rate] * (1 + spec[:drift] * (cohort_pos - 0.5))).clamp(0, 0.9)
        sub_id = pool[@rng.rand(pool.size)]
        enr = {sequence_id: seq.id, subscriber_id: sub_id, enrolled_at: enrolled, attempts: 0, created_at: enrolled, updated_at: enrolled}
        t = enrolled
        mine = []
        my_skips = Hash.new(0)
        # A goal hit lands after a random step with probability spread over the steps.
        goal_after = nil
        if @rng.rand < goal_p / 0.9 && spec[:goal_actions].any?
          goal_after = spec[:goal_actions].sample(random: @rng)
        end
        finished = false
        steps.each_with_index do |step, i|
          t += step.delay_minutes * 60 + @rng.rand(0..600)
          if t > NOW
            enr.merge!(state: "active", current_step: i, next_send_at: t)
            finished = true
            break
          end
          r = @rng.rand
          reason = if r < 0.004 then "unsubscribed"
          elsif r < 0.007 then "suppressed"
          elsif r < 0.015 && seq.exit_segment_id && i > 0 then "exit_segment"
          elsif r < 0.0155 then "send_failed"
          elsif r < 0.0175 && i > 0 then "clicked"
          end
          if reason
            enr.merge!(state: (reason == "suppressed") ? "suppressed" : "exited", exit_reason: reason, exited_at: t, current_step: i)
            finished = true
            break
          end
          if @rng.rand < spec.fetch(:skip, {}).fetch(i, 0)
            my_skips[i] += 1
            next
          end
          mine << build_delivery(step, sub_id, t)
          next unless goal_after == i
          hit_at = t + @rng.rand(600..(3 * 86_400))
          # Goal lands within the wait for the next step, if there is one.
          nxt = steps[i + 1]
          hit_at = [hit_at, t + (nxt.delay_minutes * 60) - 60].min if nxt && nxt.delay_minutes > 60
          if hit_at > NOW
            enr.merge!(state: "active", current_step: i + 1, next_send_at: [t + (nxt&.delay_minutes.to_i * 60), NOW + 3600].max)
          else
            enr.merge!(state: "exited", exit_reason: "goal", exited_at: hit_at, current_step: i + 1)
          end
          finished = true
          break
        end
        unless finished
          done = t + seq.finish_after_minutes * 60
          if done > NOW
            enr.merge!(state: "active", current_step: steps.size, next_send_at: done)
          else
            enr.merge!(state: "completed", completed_at: done, current_step: steps.size)
          end
        end
        enr[:state] ||= "active"
        # Drop an enrollment (with its emails) the index would reject, so every
        # delivery belongs to an enrollment that exists.
        if enr[:state] == "active"
          next unless active_subs.add?(sub_id)
        end
        enrollments << enr
        deliveries.concat(mine)
        my_skips.each { |i, c| @skips[i] += c }
      end
      # Uniform keys for insert_all.
      keys = %i[sequence_id subscriber_id state exit_reason enrolled_at completed_at exited_at next_send_at current_step attempts created_at updated_at]
      enrollments.map! { |e| keys.index_with { |k| e[k] } }
      enrollments.each_slice(2000) { |s| SequenceEnrollment.insert_all(s.map { |e| e.merge(state: e[:state] || "active", current_step: e[:current_step] || 0, attempts: 0) }) }
      write_deliveries(deliveries)
    end

    def build_delivery(step, sub_id, t)
      @msg += 1
      bounced = @rng.rand < 0.015
      delivered = !bounced && @rng.rand < 0.985
      d = {campaign_id: step.campaign_id, subscriber_id: sub_id, sequence_step_id: step.id, ses_message_id: "demo-#{step.id}-#{@msg}",
           status: if bounced
                     "bounced"
                   else
                     (delivered ? "delivered" : "sent")
                   end, sent_at: t,
           delivered_at: delivered ? t + @rng.rand(2..40) : nil, bounced_at: bounced ? t + @rng.rand(5..90) : nil,
           created_at: t, updated_at: t}
      events = []
      if delivered
        events << [:open, t + @rng.rand(1..30), true, "apple_mpp"] if @rng.rand < MACHINE_OPEN_RATE
        if @rng.rand < HUMAN_OPEN_RATE
          events << [:open, t + @rng.rand(300..172_800), false, nil]
        end
        if @rng.rand < HUMAN_CLICK_RATE
          events << [:click, t + @rng.rand(400..172_800), false, nil]
        end
        events << [:click, t + @rng.rand(1..15), true, "scanner_user_agent"] if @rng.rand < MACHINE_CLICK_RATE
        d[:unsubscribed_at] = t + @rng.rand(600..86_400) if @rng.rand < 0.004
      end
      raw_opens = events.select { |e| e[0] == :open }
      raw_clicks = events.select { |e| e[0] == :click }
      d[:opened_at] = raw_opens.map { |e| e[1] }.min
      d[:clicked_at] = raw_clicks.map { |e| e[1] }.min
      d[:click_count] = raw_clicks.size
      [d, events]
    end

    def write_deliveries(deliveries)
      keys = %i[campaign_id subscriber_id sequence_step_id ses_message_id status sent_at delivered_at bounced_at opened_at clicked_at unsubscribed_at click_count created_at updated_at]
      deliveries.each_slice(2000) do |slice|
        rows = slice.map { |d, _| keys.index_with { |k| d[k] } }.map { |r| r.merge(click_count: r[:click_count] || 0) }
        ids = Delivery.insert_all(rows, returning: %w[id ses_message_id]).rows.to_h { |id, mid| [mid, id] }
        opens = []
        clicks = []
        slice.each do |d, events|
          id = ids.fetch(d[:ses_message_id])
          events.each do |kind, at, automated, reason|
            if kind == :open
              opens << {delivery_id: id, opened_at: at, automated: automated, automated_reason: reason, user_agent: automated ? "Mozilla/5.0" : "Mozilla/5.0 (Macintosh) Gmail", http_method: "GET", backfilled: false, created_at: at, updated_at: at}
            else
              clicks << {delivery_id: id, clicked_at: at, url: "https://example.test/docs", honeypot: false, automated: automated, automated_reason: reason, backfilled: false, http_method: "GET", user_agent: automated ? "SecurityScanner/1.0" : "Mozilla/5.0", created_at: at, updated_at: at}
            end
          end
        end
        opens.each_slice(2000) { |s| OpenEvent.insert_all(s) }
        clicks.each_slice(2000) { |s| ClickEvent.insert_all(s) }
      end
    end
  end
end
