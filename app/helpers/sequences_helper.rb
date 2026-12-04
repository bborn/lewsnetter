module SequencesHelper
  # "Immediately", "Wait 3 days", "Wait 1 hour".
  def sequence_step_delay_label(step)
    return "Immediately" if step.delay_minutes.to_i.zero?
    "Wait #{pluralize(step.delay_amount, step.delay_unit.singularize)}"
  end

  # "On goal: tag Connected Accts, exit". Nil when the step has no action.
  def sequence_step_action_label(step)
    return unless step.action?
    outcomes = []
    outcomes << "tag #{step.action_tag}" if step.action_tag.present?
    outcomes << "exit" if step.action_exit?
    "On #{step.action_trigger}: #{outcomes.join(", ")}"
  end

  def sequence_goal_label(sequence)
    parts = []
    parts << sequence.goal_segment.name if sequence.goal_segment
    parts << sequence.goal_event_name if sequence.goal_event_name.present?
    parts.any? ? parts.join(" or ") : "—"
  end

  def sequence_finish_label(sequence)
    wait = sequence.finish_after_minutes.to_i
    tag = sequence.completed_tag.presence
    return "Ends after last step" if wait.zero? && tag.nil?
    parts = []
    parts << "Wait #{pluralize(sequence.finish_after_days, "day")}" if wait.positive?
    parts << "tag #{tag}" if tag
    parts.join(", then ")
  end

  def sequence_reentry_label(sequence)
    return "Once per subscriber" if sequence.reentry_days.nil?
    "Again after #{pluralize(sequence.reentry_days, "day")}"
  end

  # --- Analytics formatting and charts -----------------------------------

  EXIT_LABELS = {
    goal: "Hit the goal", completed: "Completed", unsubscribed: "Unsubscribed",
    rule: "Left by an exit rule", suppressed: "Suppressed or send failed", in_progress: "Still in progress"
  }.freeze

  def sequence_count(n) = number_with_delimiter(n.to_i)

  # "12.3%"; "<0.1%" for a real but tiny share; "—" when there is no base.
  def sequence_pct(ratio, digits: 1, strip: true)
    return "—" if ratio.nil?
    return "0%" if ratio.zero?
    pct = ratio * 100
    return "<0.1%" if pct < 0.05 && digits == 1
    # Never round 99.6% up to "100%": someone did not make it.
    digits += 1 while pct < 100 && pct.round(digits) >= 100
    "#{number_with_precision(pct, precision: (pct >= 100) ? 0 : digits, strip_insignificant_zeros: strip)}%"
  end

  def sequence_days(days)
    return "—" if days.nil?
    return "#{(days * 24).round} hours" if days < 1
    "#{number_with_precision(days, precision: 1, strip_insignificant_zeros: true)} days"
  end

  def sequence_primary_label(primary) = (primary == :goal) ? "Goal rate" : "Completion rate"

  # Width of the neutral reach bar as a percentage of everyone enrolled.
  def sequence_bar_pct(value, total)
    return 0 if total.to_i.zero?
    [(value.to_f / total * 100), 100].min.round(2)
  end

  # Segments for the exit bar: [{key:, label:, n:, pct:}] with nonzero ones first-class.
  def sequence_exit_segments(totals, enrolled)
    (Sequences::Analytics::CATEGORIES + [:in_progress]).map do |key|
      n = totals.fetch(key, 0)
      {key: key, label: EXIT_LABELS.fetch(key), n: n, pct: enrolled.zero? ? 0 : n.fdiv(enrolled) * 100}
    end
  end

  def sequence_week_label(date) = date.strftime("%b %-d")

  # Rounds a ratio up to a tidy axis maximum (5%, 10%, 20%, 25%, 50%, 100%).
  def sequence_axis_max(ratio)
    [0.02, 0.04, 0.1, 0.2, 0.3, 0.5, 1.0].find { |m| ratio.to_f <= m } || 1.0
  end

  # Weekly rate bars. Filled = mature cohort; outline = cohorts that can still
  # change (members mid-sequence); a dot = fewer than MIN_COHORT people.
  def sequence_cohort_chart(cohorts, primary)
    kind = (primary == :goal) ? "goal" : "completed"
    word = (primary == :goal) ? "reached the goal" : "completed"
    left, plot_w, plot_h, top, bottom = 44, 700, 132, 14, 26
    width = left + plot_w
    height = top + plot_h + bottom
    step = plot_w.fdiv(cohorts.size)
    bar_w = [step - 8, 6].max
    ymax = sequence_axis_max(cohorts.filter_map { |c| c[:rate] }.max)
    y = ->(r) { top + plot_h - (r / ymax * plot_h) }

    content_tag(:svg, viewBox: "0 0 #{width} #{height}", role: "img", class: "w-full h-auto",
      "aria-label": "Share of each weekly enrollment cohort that #{word}, last #{cohorts.size} weeks") do
      parts = []
      [0, ymax / 2, ymax].each do |tick|
        parts << tag.line(x1: left, x2: width, y1: y.call(tick), y2: y.call(tick), class: "sq-stroke-grid", "stroke-width": 1)
        parts << tag.text(sequence_pct(tick, digits: 0), x: left - 8, y: y.call(tick) + 4, "text-anchor": "end", class: "sq-text")
      end
      cohorts.each_with_index do |c, i|
        x = left + i * step + (step - bar_w) / 2
        label = "Week of #{sequence_week_label(c[:week])}: #{c[:n]} enrolled"
        label += ", #{sequence_pct(c[:rate])} #{word}" if c[:rate]
        label += c[:mature] ? "" : " (still maturing: some are mid-sequence)"
        label += " (too few to show a rate)" if c[:n].positive? && c[:rate].nil?
        group = []
        group << tag.title(label)
        if c[:rate]
          h = [c[:rate] / ymax * plot_h, 1.5].max
          top_y = top + plot_h - h
          if c[:mature]
            r = [4, h, bar_w / 2].min
            group << tag.path(d: "M#{x},#{top + plot_h} V#{top_y + r} Q#{x},#{top_y} #{x + r},#{top_y} H#{x + bar_w - r} Q#{x + bar_w},#{top_y} #{x + bar_w},#{top_y + r} V#{top + plot_h} Z",
              class: "sq-fill-#{kind}")
          else
            group << tag.rect(x: x + 0.75, y: top_y + 0.75, width: bar_w - 1.5, height: h - 0.75, rx: 2, fill: "none",
              class: "sq-stroke-#{kind}", "stroke-width": 1.5, "stroke-dasharray": "3 2")
          end
        elsif c[:n].positive?
          group << tag.circle(cx: x + bar_w / 2, cy: top + plot_h - 3, r: 2, class: "sq-fill-reach")
        end
        group << tag.rect(x: left + i * step, y: top, width: step, height: plot_h + bottom - 8, fill: "transparent")
        parts << tag.g(safe_join(group), "data-week": c[:week].to_s, "data-n": c[:n])
        if (cohorts.size - 1 - i) % 4 == 0
          parts << tag.text(sequence_week_label(c[:week]), x: x + bar_w / 2, y: height - 8, "text-anchor": "middle", class: "sq-text")
        end
      end
      safe_join(parts)
    end
  end

  # Index sparkline: weekly rate, zero-based per row. Solid segments join
  # mature cohorts, dashed ones lead into cohorts still maturing, gaps break
  # the line. Nil when fewer than two weeks have a rate.
  def sequence_sparkline(cohorts, primary)
    points = cohorts.each_with_index.filter_map { |c, i| [i, c] if c[:rate] }
    return if points.size < 2
    w, h, pad = 112, 28, 3
    ymax = [points.map { |_, c| c[:rate] }.max, 0.0001].max
    x = ->(i) { pad + i * (w - 2 * pad).fdiv(cohorts.size - 1) }
    y = ->(r) { h - pad - r / ymax * (h - 2 * pad) }
    kind = (primary == :goal) ? "goal" : "completed"
    last_i, last = points.last

    content_tag(:svg, viewBox: "0 0 #{w} #{h}", width: w, height: h, role: "img", class: "block",
      "aria-label": "#{sequence_primary_label(primary)} by enrollment week, latest #{sequence_pct(last[:rate])}") do
      parts = [tag.line(x1: pad, x2: w - pad, y1: h - pad, y2: h - pad, class: "sq-stroke-grid", "stroke-width": 1)]
      points.each_cons(2) do |(i, a), (j, b)|
        next if j - i > 1 # a gap week breaks the line
        dashed = !(a[:mature] && b[:mature])
        parts << tag.line(x1: x.call(i), y1: y.call(a[:rate]), x2: x.call(j), y2: y.call(b[:rate]), class: "sq-stroke-#{kind}", "stroke-width": 1.5,
          "stroke-linecap": "round", "stroke-dasharray": (dashed ? "2 2.5" : nil))
      end
      parts << tag.circle(cx: x.call(last_i), cy: y.call(last[:rate]), r: 3.5, class: "sq-fill-ring")
      parts << if last[:mature]
        tag.circle(cx: x.call(last_i), cy: y.call(last[:rate]), r: 2.5, class: "sq-fill-#{kind}")
      else
        tag.circle(cx: x.call(last_i), cy: y.call(last[:rate]), r: 2, class: "sq-fill-ring sq-stroke-#{kind}", "stroke-width": 1.5)
      end
      safe_join(parts)
    end
  end

  # Time-to-goal histogram: seven fixed buckets, every bar labelled.
  def sequence_ttg_chart(ttg)
    buckets = ttg[:buckets]
    left, plot_w, plot_h, top, bottom = 8, 736, 110, 18, 28
    width = left + plot_w
    height = top + plot_h + bottom
    step = plot_w.fdiv(buckets.size)
    bar_w = step - 12
    max = [buckets.map { |b| b[:n] }.max, 1].max

    content_tag(:svg, viewBox: "0 0 #{width} #{height}", role: "img", class: "w-full h-auto",
      "aria-label": "How long goal hits took after enrollment, #{ttg[:n]} people") do
      parts = [tag.line(x1: left, x2: width, y1: top + plot_h, y2: top + plot_h, class: "sq-stroke-grid", "stroke-width": 1)]
      buckets.each_with_index do |b, i|
        x = left + i * step + 6
        h = b[:n].zero? ? 0 : [b[:n].fdiv(max) * plot_h, 1.5].max
        ty = top + plot_h - h
        r = [4, h, bar_w / 2].min
        parts << tag.g(
          safe_join([
            tag.title("#{b[:label]}: #{b[:n]} of #{ttg[:n]} (#{sequence_pct(b[:n].fdiv(ttg[:n]))})"),
            (h.positive? ? tag.path(d: "M#{x},#{top + plot_h} V#{ty + r} Q#{x},#{ty} #{x + r},#{ty} H#{x + bar_w - r} Q#{x + bar_w},#{ty} #{x + bar_w},#{ty + r} V#{top + plot_h} Z", class: "sq-fill-goal") : nil),
            tag.text(b[:n], x: x + bar_w / 2, y: ty - 5, "text-anchor": "middle", class: "sq-text"),
            tag.text(b[:label], x: x + bar_w / 2, y: height - 8, "text-anchor": "middle", class: "sq-text")
          ].compact), "data-bucket": b[:label], "data-n": b[:n]
        )
      end
      safe_join(parts)
    end
  end
end
