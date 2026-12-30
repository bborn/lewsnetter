# Renders a Campaign's body into per-recipient HTML + text, performing
# variable substitution against the Subscriber's name / email / custom_attributes.
#
# Three authoring paths are supported:
#
#   1. Markdown body (preferred): `campaign.body_markdown` is rendered to HTML
#      with commonmarker (SAFE — no raw HTML pass-through) and substituted into
#      the email template's `{{body}}` placeholder. If the template has no
#      `{{body}}` placeholder, the rendered HTML is appended at the end of the
#      template's `<mj-body>` as a final `<mj-section>`.
#   2. Raw MJML body (legacy): `campaign.body_mjml` is used directly. This is
#      kept working so existing campaigns don't break, but is no longer the
#      foregrounded authoring path.
#
#   3. Blocks: `campaign.body_blocks`, when present, is the whole email and
#      wins over the other two. EmailBlocks compiles it once per campaign with
#      the Liquid tags left in; here each recipient's details are filled into
#      that HTML. It skips Premailer, because the compiler already writes
#      inline styles.
#
# After body resolution the pipeline is the same in the first two paths:
#
#   - Substitute {{name}} / {{first_name}} / {{last_name}} / {{email}} / {{external_id}} /
#     {{unsubscribe_url}} / {{sender_postal_address}} and any top-level key from
#     subscriber.custom_attributes. {{subscriber.name}} and so on work too
#     (see SubscriberFields).
#   - Compile MJML → HTML with MjmlCompiler.
#   - Inline CSS with Premailer (so Outlook + Gmail don't strip <style> blocks).
#   - Add the hidden preheader and build a plain-text alternative.
#   - Add the team's saved postal address at the end of a marketing email that
#     doesn't already show it.
#   - Return html + text + the personalized subject + preheader.
#
# Escaping. Values substituted into the email are data, not markup: every
# `{{ ... }}` output is HTML-escaped by default, and in a Markdown body the
# characters that could start a link or image (`[`, `]`, `\`, and `://`, `www.`
# and `@`, which the Markdown renderer would auto-link) are backslash-escaped too, so "[x](https://evil.example)"
# in a subscriber's attribute prints as typed instead of becoming a link.
# Ordinary values ("AT&T", "O'Brien", "Acme (UK)", "Smith [London]") read the
# same as typed. Escaping runs as a last filter on each output tag, after the
# author's own filters. Exceptions:
#
#   - `{{ x | raw }}` opts out for a value that holds trusted HTML on purpose
#     (e.g. `{{ custom_data.bio_html | raw }}`). In a Markdown body raw HTML is
#     dropped by the Markdown renderer anyway, so use it in MJML bodies and
#     templates.
#   - A tag that already ends in `| escape` / `| h` / `| escape_once` is not
#     escaped a second time (Markdown link characters are still neutralised).
#   - Our own values (unsubscribe_url) and the `{{name}}` placeholder printed
#     for a missing attribute are never escaped.
#   - Subject, preheader and plain-text-only bodies are not HTML, so they get
#     no escaping (the preheader is escaped when it is written into the HTML).
#
# Links: after compiling, any href whose scheme is not http, https, mailto,
# tel or sms (e.g. `javascript:`, `data:`, `vbscript:`) is replaced with `#`.
# Relative and fragment links are kept.
#
# Unknown variables (e.g. {{foo}} where the subscriber has no `foo` attribute)
# are intentionally left in place so a user sending a test to themselves
# notices the template is broken and fixes it.
class CampaignRenderer
  # `unsubscribe_url` is this recipient's own link, the same one
  # {{unsubscribe_url}} printed. SesSender puts it in List-Unsubscribe.
  Result = Struct.new(:html, :text, :subject, :preheader, :unsubscribe_url, keyword_init: true)

  BODY_PLACEHOLDER = "{{body}}".freeze

  # Inline style for the hidden honeypot link (see #prepend_honeypot_link).
  HONEYPOT_STYLE = "display:none !important;mso-hide:all;visibility:hidden;" \
    "font-size:0;line-height:0;max-height:0;max-width:0;overflow:hidden;opacity:0".freeze

  # The Liquid that is parsed for what the author typed. EmailBlocks checks the
  # same thing.
  def self.liquid_source(string)
    rewrite_legacy_fallback_syntax(rewrite_intercom_syntax(string))
  end

  # Rewrite legacy `{{var|fallback}}` → `{{ var | default: "fallback" }}`.
  #
  # The pattern is intentionally strict: NO whitespace around the pipe and
  # NO whitespace in the fallback word. This distinguishes Lewsnetter's
  # original syntax (always written compact, e.g. `{{subdomain|app}}`) from
  # standard Liquid (`{{ var | upcase }}` or `{{ var | default: "x" }}`),
  # which we let Liquid parse natively.
  def self.rewrite_legacy_fallback_syntax(string)
    string.gsub(/\{\{\s*(\w+)\|([^}|:\s][^}|:]*?)\s*\}\}/) do
      key, fallback = $1, $2.strip
      escaped = fallback.gsub("\\", "\\\\").gsub('"', '\\"')
      %({{ #{key} | default: "#{escaped}" }})
    end
  end

  # Intercom's merge-tag dialect, as found in bodies ported from Intercom
  # Series:
  #   {{ first_name | fallback: "there" }} → {{ first_name | default: "there" }}
  #   https://%7B%7B%20custom_data.subdomain%20%7D%7D.example.com
  #     (Intercom stored some tags URL-encoded inside links) → decoded
  # `custom_data.*` and `company.*` lookups resolve through #variables.
  INTERCOM_FALLBACK = /\|\s*fallback\s*:/
  ENCODED_TAG = /%7B%7B(.*?)%7D%7D/i

  def self.rewrite_intercom_syntax(string)
    string
      .gsub(ENCODED_TAG) { "{{#{CGI.unescape($1)}}}" }
      .gsub(/\{\{[^}]*\}\}/) { |tag| tag.gsub(INTERCOM_FALLBACK, "| default:") }
  end

  private_class_method :rewrite_legacy_fallback_syntax, :rewrite_intercom_syntax

  # Optional `delivery:` arg enables open-pixel injection + click rewriting.
  # When nil (preview / test-render paths), the email is returned without
  # tracking markup so previews don't pollute stats and don't crash on the
  # in-memory placeholder subscriber. SesSender always passes a real Delivery
  # for production sends.
  #
  # `for_send:` raises TooLong for a block email that Gmail would cut short.
  # Previews and test sends still show it to the author.
  #
  # `refuse_url:` is for the first email to somebody a sign-up form added without
  # asking them to confirm. A line at the end says so, with this link.
  def initialize(campaign:, subscriber:, delivery: nil, preview_identity: nil, for_send: false, refuse_url: nil)
    @campaign = campaign
    @subscriber = subscriber
    @delivery = delivery
    @preview_identity = preview_identity
    @for_send = for_send
    @refuse_url = refuse_url
  end

  def call
    return plain_text_result if @campaign.plain_text_only?

    html = render_html
    # Built before tracking so the text part shows the real link targets.
    text = html_to_text(html)
    if (address = missing_postal_address(text))
      html = append_address_footer(html, address)
      text = "#{text}\n\n#{address}"
    end
    if @refuse_url
      html = append_footer(html, "#{WHY} <a href=\"#{ERB::Util.html_escape(@refuse_url)}\" style=\"color:#757575\">#{Signups::ConfirmationEmail::REFUSE}</a>")
      text = "#{text}\n\n#{refuse_text}"
    end
    html = add_preheader(html, preheader)
    html = inject_tracking(html) if @delivery
    Result.new(
      html: html,
      text: text,
      subject: subject,
      preheader: preheader,
      unsubscribe_url: unsubscribe_url
    )
  end

  # The email with this person's details in it, before Premailer, which
  # downloads the stylesheets it links to.
  def built_html
    @built_html ||= if @campaign.body_blocks?
      substitute(EmailBlocks.compile(@campaign).html)
    else
      MjmlCompiler.compile(resolved_mjml, source: [mjml_source, @campaign.body_markdown])
    end
  end

  # This person's values as text, under the names a tag can use, for the block
  # editor to show. Their unsubscribe link works, so it stays out.
  def printable_variables
    flatten = lambda do |values, prefix|
      values.each_with_object({}) do |(key, value), out|
        next if key.to_s == "unsubscribe_url"
        if value.is_a?(Hash)
          out.merge!(flatten.call(value, "#{prefix}#{key}."))
        elsif value.present? || value == 0
          out["#{prefix}#{key}"] = Array(value).join
        end
      end
    end
    vars = string_keyed_variables
    flatten.call({"subscriber" => subscriber_fields(vars)}.merge(vars), "")
  end

  private

  # Pure plain-text path: `body_markdown` IS the email body, sent verbatim as
  # text/plain. No MJML, no email_template, no HTML part, and no open-pixel /
  # click-tracking — a plain-text email is intentionally tracker-free. Liquid
  # variable substitution still runs (personalization + {{unsubscribe_url}}),
  # and the author's line breaks are preserved (no whitespace collapsing the
  # the HTML alternative's text part does).
  def plain_text_result
    text = substitute(@campaign.body_markdown.to_s, escape: nil)
    address = missing_postal_address(text)
    text = "#{text.rstrip}\n\n#{address}" if address
    text = "#{text.rstrip}\n\n#{refuse_text}" if @refuse_url
    Result.new(
      html: nil,
      text: text,
      subject: subject,
      preheader: substitute(@campaign.preheader.to_s, escape: nil),
      unsubscribe_url: unsubscribe_url
    )
  end

  # One line, whatever is in it: an answer to a sign-up form can have several.
  def subject = substitute(@campaign.subject.to_s, escape: nil).gsub(/\s*[\r\n]+\s*/, " ")

  def preheader = @preheader ||= substitute(@campaign.preheader.to_s, escape: nil)

  # The team's saved postal address on one line, nil when none is saved.
  def sender_postal_address
    @sender_postal_address ||= PostalAddress.one_line(@campaign.team&.ses_configuration&.physical_postal_address)
  end

  # The saved address, when this is a marketing email that doesn't show it.
  def missing_postal_address(text)
    return unless sender_postal_address && @campaign.marketing?
    sender_postal_address unless PostalAddress.include?(text, sender_postal_address)
  end

  # Mid-grey reads on both light and dark template backgrounds.
  ADDRESS_FOOTER_STYLE = "padding:16px 24px;text-align:center;font-family:Helvetica,Arial,sans-serif;" \
    "font-size:12px;line-height:18px;color:#757575".freeze

  WHY = "You get this because your address was typed into a sign-up form."

  def refuse_text = "#{WHY} #{Signups::ConfirmationEmail::REFUSE}: #{@refuse_url}"

  def append_address_footer(html, address) = append_footer(html, ERB::Util.html_escape(address))

  def append_footer(html, words)
    footer = %(<div style="#{ADDRESS_FOOTER_STYLE}">#{words}</div>)
    close = html.rindex(/<\/body>/i)
    close ? html.dup.insert(close, footer) : "#{html}#{footer}"
  end

  def render_html
    @render_html ||= if @campaign.body_blocks?
      # Before anything reads it, so a huge one costs little.
      raise TooLong, TOO_LONG if @for_send && sent_size(built_html) > EmailBlocks::GMAIL_CUTS_AT
      neutralize_unsafe_hrefs(built_html)
    else
      # Bad MJML compiles to "" outside development.
      raise "Campaign #{@campaign.id} MJML compiled to empty HTML" if built_html.blank?
      # Last, because inlining writes the HTML out again.
      neutralize_unsafe_hrefs(inline_styles(built_html))
    end
  end

  BARE_AMPERSAND = /&(?!#?\w+;)/

  TooLong = Class.new(StandardError)
  TOO_LONG = "Gmail will cut this email short. With merge tags filled in and links tracked it is over 102 KB."

  # About how big the email is once opens and clicks are tracked and the hidden
  # preheader is in. A tracking link holds the address it leads to, and that
  # takes a third more room. Tracking writes a non-breaking space, 2 bytes, as
  # &nbsp;, 6 bytes, and a bare & as &amp;.
  def sent_size(html)
    links = html.scan(/\shref="(https?:[^"]*)"/i).sum { |(url)| 100 + tracking_host.bytesize + url.bytesize / 3 }
    hidden = preheader.present? ? ERB::Util.html_escape(preheader) : ""
    html.bytesize + links + 600 + hidden.bytesize + (hidden.empty? ? 0 : 1_200) + 4 * (html.count("\u00a0") + hidden.count("\u00a0") + html.scan(BARE_AMPERSAND).size)
  end

  TooDeep = Class.new(StandardError)
  TOO_DEEP = "The HTML in this email is nested too deeply to send."

  def inline_styles(html)
    raise TooDeep, TOO_DEEP if cut_short?(html)
    EmailInliner.new(html, with_html_string: true, warn_level: Premailer::Warnings::SAFE).to_inline_css
  end

  # Premailer's parser stops reading at 256 levels and drops the rest without
  # saying so, often with the footer. This reads a copy the way Premailer does,
  # with a marker at the end, and looks whether the marker got through. If it
  # didn't, this one email fails: without a footer, the send check would stop
  # the email for everyone after this person too.
  def cut_short?(html)
    return false unless (close = html.rindex(/<\/body>/i))
    marker = SecureRandom.hex(16)
    doc = Nokogiri::HTML4(html.dup.insert(close, "<!--#{marker}-->"), nil, "BINARY", &:recover)
    doc.xpath("//comment()").none? { |comment| comment.content == marker }
  end

  SAFE_HREF_SCHEMES = %w[http https mailto tel sms].freeze
  START_TAG = /<[a-z](?>[^"'>]+|"[^"]*"|'[^']*')*+(?:>|["'].*\z|\z)/mi
  ATTRIBUTE = /(?<=[\s"'\/])([^\s>\/=]+)(\s*=\s*)("[^"]*"|'[^']*'|[^\s"'>][^\s>]*)/
  # Outlook reads tags inside some comments. A comment or stylesheet ends where
  # it ends, whatever quotes are in it.
  TAG_OR_ASIDE = /<!--.*?(?:-->|\z)|<style\b.*?(?:<\/style|\z)|#{START_TAG}/mi

  # Replaces an href whose scheme is not in SAFE_HREF_SCHEMES with "#". Only
  # attributes of tags count: the same letters in the words of an email, or
  # inside another attribute, are text and stay as they are.
  #
  # The patterns expect HTML that Premailer has written out: every value in
  # quotes, every tag closed. Block emails skip Premailer.
  #
  # They don't read HTML the way a browser does in every case, so
  # the result is then read with a browser's rules. A link they missed is
  # changed there, and only then is the HTML written out again.
  def neutralize_unsafe_hrefs(html)
    rewritten = html.gsub(TAG_OR_ASIDE) do |part|
      part.gsub(START_TAG) do |tag|
        tag.gsub(ATTRIBUTE) do |attribute|
          name, equals, value = $1, $2, $3
          next attribute if !name.casecmp?("href") || safe_href?(value)
          quote = value[/\A["']/] || '"'
          "#{name}#{equals}#{quote}##{quote}"
        end
      end
    end
    # With its limits on, the parser raises for very deeply nested HTML.
    doc = Nokogiri::HTML5(rewritten, max_tree_depth: -1, max_attributes: -1)
    missed = doc.css("[href]").reject { |element| safe_scheme?(element["href"]) }
    return rewritten if missed.empty?
    missed.each { |element| element["href"] = "#" }
    doc.to_html
  end

  # The value is decoded first, so every entity a browser knows is read here
  # too. A value it can't read counts as unsafe.
  def safe_href?(value)
    href = Nokogiri::HTML5.fragment("<a href=#{value}>").at_css("a")&.[]("href")
    href ? safe_scheme?(href) : false
  end

  # Whitespace and control characters are stripped first, because browsers
  # ignore those inside a scheme ("java&#9;script:").
  def safe_scheme?(href)
    scheme = href.gsub(/[\x00-\x20\u00a0\u200b-\u200d\ufeff]/, "")[/\A([a-z][a-z0-9+.-]*):/i, 1]
    scheme.nil? || SAFE_HREF_SCHEMES.include?(scheme.downcase)
  end

  # ──────────────────────────────────────────────────────────────────────
  # Tracking injection (Phase 2)
  # ──────────────────────────────────────────────────────────────────────
  # Walks the final HTML, rewrites every trackable <a href> to go through
  # the click redirect controller, adds the hidden honeypot link at the top
  # of <body>, and appends a 1x1 open pixel just before </body>. We parse with Nokogiri rather than regexing the HTML because
  # MJML's output has nested anchors inside table cells and a regex would
  # mis-handle attributes that contain '>'.
  def inject_tracking(html)
    doc = Nokogiri::HTML5(html, max_tree_depth: -1, max_attributes: -1)
    rewrite_links(doc)
    prepend_honeypot_link(doc)
    append_pixel(doc)
    # `to_html` re-serializes back to a full document; for email we want a
    # well-formed <html><body>… same as Premailer produced, so this is fine.
    doc.to_html
  rescue => e
    # Never let tracking injection break a send. Log + return the original
    # HTML so the recipient gets the email (just without analytics).
    Rails.logger.warn(
      "[CampaignRenderer] tracking injection failed for delivery=#{@delivery&.id}: " \
      "#{e.class}: #{e.message}"
    )
    html
  end

  def rewrite_links(doc)
    doc.css("a[href]").each do |a|
      href = a["href"].to_s
      next unless trackable_link?(href)
      # One bad link must not cost the whole email its open pixel: leave it
      # untracked and carry on.
      a["href"] = click_tracking_url_for(href)
    rescue => e
      Rails.logger.warn(
        "[CampaignRenderer] click tracking skipped for delivery=#{@delivery&.id} " \
        "url=#{href.truncate(120)}: #{e.class}: #{e.message.truncate(200)}"
      )
    end
  end

  # One invisible tracked link per email that no person can see, tab to, or
  # have read aloud: empty (no text, so nothing in the plain-text part),
  # display:none plus `mso-hide:all` for Outlook's Word renderer,
  # aria-hidden, and out of the tab order. Link scanners request every href
  # in the message regardless of styling, so a hit on this link marks that
  # delivery's burst of clicks as machine traffic (see ClickEvent).
  #
  # Placed first in <body> so a scanner that caps how many links it follows
  # still reaches it.
  def prepend_honeypot_link(doc)
    body = doc.at_css("body")
    return unless body

    a = Nokogiri::XML::Node.new("a", doc)
    a["href"] = honeypot_tracking_url
    a["aria-hidden"] = "true"
    a["tabindex"] = "-1"
    a["data-lewsnetter-hp"] = "1"
    a["style"] = HONEYPOT_STYLE
    if body.children.first
      body.children.first.add_previous_sibling(a)
    else
      body.add_child(a)
    end
  end

  def append_pixel(doc)
    body = doc.at_css("body") || doc.root
    return unless body

    img = Nokogiri::XML::Node.new("img", doc)
    img["src"] = open_tracking_url
    img["width"] = "1"
    img["height"] = "1"
    img["alt"] = ""
    img["style"] = "display:none;border:0;height:1px;width:1px"
    body.add_child(img)
  end

  # Skip:
  # - anything but a web address: mailto:, tel: and sms: have no click to
  #   track, and a #section link doesn't leave the email
  # - absolute unsubscribe URLs (we don't want a tracking hop on the
  #   List-Unsubscribe link; that path needs to stay exactly what we put in
  #   the List-Unsubscribe header)
  def trackable_link?(href)
    return false unless /\A\s*https?:/i.match?(href)
    return false if href.include?("/unsubscribe/") || href == @refuse_url
    true
  end

  def click_tracking_url_for(original_url)
    token = @delivery.signed_click_token(url: original_url)
    Rails.application.routes.url_helpers.tracking_click_url(token, **default_url_options)
  end

  def honeypot_tracking_url
    token = @delivery.signed_click_token(url: nil, honeypot: true)
    Rails.application.routes.url_helpers.tracking_click_url(token, **default_url_options)
  end

  def open_tracking_url
    Rails.application.routes.url_helpers.tracking_open_url(@delivery.tracking_token, **default_url_options)
  end

  # URL options for the open-pixel + click-tracking absolute URLs.
  #
  # The host is resolved through the SAME single resolver the unsubscribe
  # link uses (UnsubscribeUrlHelper.host_for): when the team has configured
  # a branded email subdomain, the pixel + click URLs share that host with
  # the unsubscribe link; otherwise both fall back to the app-wide default
  # (BASE_URL → action_mailer.default_url_options[:host]). One host per
  # email — better branding and a mild deliverability win.
  def default_url_options
    {
      host: tracking_host,
      # Hard-default protocol so URLs include https:// in environments where
      # default_url_options doesn't carry a protocol (test, sometimes dev).
      protocol: "https"
    }
  end

  # The hostname this team's email links use. Delegates to the shared
  # resolver so unsubscribe + pixel + click never drift apart.
  def tracking_host
    UnsubscribeUrlHelper.host_for(team: @campaign.team) || "localhost"
  end

  # Resolves the final MJML source to compile.
  # - Markdown path: render markdown → HTML, substitute into template's
  #   `{{body}}` placeholder (or append if missing).
  # - Legacy path: use `campaign.body_mjml`, falling back to the template body.
  def resolved_mjml
    source = mjml_source
    if @campaign.body_markdown.present?
      raise "Campaign #{@campaign.id} has body_markdown but no email_template to host {{body}}" if source.blank?

      # Substitute variables in the markdown source BEFORE compiling to HTML.
      # Commonmarker URL-encodes any `{` and `}` it finds in an href, so a link
      # like `[Open](https://{{subdomain}}.example.com)` would become
      # `https://%7B%7Bsubdomain%7D%7D.example.com`, which a substitute pass
      # after rendering couldn't match. Substituting first lets URL
      # placeholders survive markdown rendering as real values.
      #
      # The template is substituted on its own, with {{body}} rendered as a
      # random marker, and the body goes in afterwards. Running Liquid again
      # over the joined MJML would evaluate subscriber values that the first
      # pass put into the body, and a stray `{% if` in one would make the
      # whole pass fail and leave the template's {{unsubscribe_url}} raw.
      # The marker is random so a subscriber value printed by the template
      # (say a name of "{{body}}") can't stand in for the real placeholder.
      substituted_markdown = substitute(@campaign.body_markdown, escape: :markdown)
      body_mj_section = markdown_to_mj_section(substituted_markdown)
      marker = "lewsnetter-body-#{SecureRandom.hex(16)}"
      inject_body(substitute(source, {"body" => marker}), body_mj_section, marker: marker)
    else
      raise "Campaign #{@campaign.id} has no body_markdown, no body_mjml and no email_template body" if source.blank?
      substitute(source)
    end
  end

  def mjml_source
    return @campaign.body_mjml if @campaign.body_markdown.blank? && @campaign.body_mjml.present?
    @campaign.email_template&.mjml_body
  end

  # Wraps the markdown-rendered HTML in an `<mj-section><mj-column><mj-text>`
  # so it slots into a template body without breaking MJML structure.
  def markdown_to_mj_section(markdown)
    html = markdown_to_html(markdown)
    <<~MJML
      <mj-section>
        <mj-column>
          <mj-text>
            #{html}
          </mj-text>
        </mj-column>
      </mj-section>
    MJML
  end

  def markdown_to_html(markdown)
    # SAFE: no raw HTML pass-through. Users author markdown, not HTML.
    # GFM-style features: tables, strikethrough, autolinks. No unsafe HTML.
    # `header_ids: nil` disables the auto-anchor `<a class="anchor">` injection
    # — email clients don't have a URL bar to copy fragment links from, and the
    # extra `<a>` inside headings breaks Premailer's style inlining for headers.
    Commonmarker.to_html(markdown.to_s, options: {
      parse: {smart: true},
      # escaped_char_spans: false keeps a backslash-escaped character (see
      # OutputEscaping) as plain text instead of wrapping it in a <span>.
      render: {hardbreaks: false, unsafe: false, escaped_char_spans: false},
      extension: {header_ids: nil}
    })
  end

  # Substitutes the body MJML section into the template at `marker` (what
  # the template's `{{body}}` rendered to). If the template doesn't include
  # the placeholder, inserts the section before the last `</mj-body>` (the
  # template's own, not one printed from subscriber data) so the body still
  # renders and the user notices the missing placeholder and can add it.
  #
  # Block form of `sub`: a replacement string would read \\, \0, \& and \'
  # in the body (e.g. inside a code span) as backreferences.
  def inject_body(template_mjml, body_mj_section, marker: BODY_PLACEHOLDER)
    if template_mjml.include?(marker)
      template_mjml.sub(marker) { body_mj_section }
    elsif (close = template_mjml.rindex("</mj-body>"))
      template_mjml.dup.insert(close, "#{body_mj_section}\n")
    else
      # Template has no </mj-body> — fall back to concatenating. This is
      # almost certainly broken MJML but we'd rather render something and
      # let the user fix it than swallow the error silently.
      "#{template_mjml}\n#{body_mj_section}"
    end
  end

  # Render via Liquid (https://shopify.github.io/liquid/). Standard syntax:
  #   {{ var }}
  #   {{ var | default: "fallback" }}
  #   {{ var | upcase }}
  #   {% if var %}…{% endif %}
  #
  # Backwards-compat shim: legacy `{{key|fallback}}` (Lewsnetter's old
  # custom syntax, no spaces, fallback as a bare word) is rewritten to
  # Liquid's `{{ key | default: "fallback" }}` BEFORE Liquid parses.
  # This means existing campaign bodies keep working without a one-shot
  # migration.
  #
  # Lewsnetter convention: unknown variables (no fallback) stay in place
  # so the user notices the broken template. Liquid's default is to
  # render unknowns as empty — we pre-fill missing vars with their own
  # `{{name}}` literal so the output round-trips.
  def substitute(string, overrides = {}, escape: :html)
    return string if string.blank?

    source = self.class.liquid_source(string)
    template = Liquid::Template.parse(source, error_mode: :lax)
    vars = string_keyed_variables.merge(overrides)
    add_subscriber_fields!(vars, source)
    fill_unknown_vars_with_literals!(vars, template)
    add_escaping_filters!(template.root) if escape
    LimitedLiquid.render(template, vars, filters: [MissingAttributeFilters, OutputEscaping],
      registers: {lewsnetter_escape: escape}, exception_renderer: ->(error) { escape_message(error.to_s, escape) })
  rescue Liquid::SyntaxError => e
    Rails.logger.warn("[CampaignRenderer] Liquid parse failed: #{e.message} — leaving source unchanged")
    string
  end

  # Liquid prints its error messages in the email, so they are output too.
  def escape_message(message, escape)
    case escape
    when nil then message
    when :markdown then CGI.escapeHTML(message).gsub(OutputEscaping::MARKDOWN_SPECIALS) { |c| "\\#{c}" }
    else CGI.escapeHTML(message)
    end
  end

  # Prints as its own `{{name}}` tag, but counts as missing in conditions,
  # the default filter, lookups inside it ({{tags.size}}, {{user.first}}),
  # the size filter, loops and split (see MissingAttributeFilters). Text
  # filters such as truncate, slice, strip and upcase still work on the tag
  # text, so the author keeps seeing the marker.
  class UnknownVariable < String
    def to_liquid_value = nil

    def key?(_key) = true

    def [](*) = nil

    def size = 0

    def empty? = true
  end

  # Lets people write {{subscriber.first_name}} for {{first_name}}. Only the
  # fields inside it exist: on its own, {{subscriber}} is still an unknown
  # variable, so it never prints everything we hold about a person.
  class SubscriberFields < UnknownVariable
    NAMES = %w[name first_name last_name email external_id].freeze

    def initialize(fields)
      super("{{subscriber}}")
      @fields = fields
    end

    def [](key) = @fields[key]
  end

  # Filters that treat a missing attribute as empty rather than as its
  # `{{name}}` text. split gives an empty list, so `| size` is 0 and a loop
  # over it runs zero times.
  module MissingAttributeFilters
    def split(input, pattern)
      input.is_a?(UnknownVariable) ? [] : super
    end
  end

  # A value that is already safe to print as is (our own URLs).
  class SafeText < String; end

  # Liquid filters behind the escape-by-default output. `lewsnetter_escape`
  # and `lewsnetter_neutralize_markdown` are added to each output tag by
  # #add_escaping_filters!; `raw` is the author-facing opt-out and does
  # nothing itself (its presence stops the escape filter being added).
  module OutputEscaping
    # Link/image syntax (`[`, `]`, and `\` so a value can't cancel our own
    # escape) plus the three things the GFM autolink extension turns into a
    # link on its own: `://`, `www.` and `@`.
    MARKDOWN_SPECIALS = /[\\\[\]@]|:(?=\/\/)|(?<=www)\./i
    # What makes a heading, a list, a line, a table or code of a new line. A
    # value can have several, like a long answer to a sign-up form.
    MARKDOWN_LINE_STARTS = /(?<=[\r\n])[ \t]*(\d*)([#*+\-=~`_|]|(?<=\d)[.)])/

    def raw(input) = input

    def lewsnetter_escape(input)
      escape_output(input) do |string|
        if @context.registers[:lewsnetter_escape] == :markdown
          neutralize_markdown(string.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;"))
        else
          CGI.escapeHTML(string)
        end
      end
    end

    def lewsnetter_neutralize_markdown(input)
      return input unless @context.registers[:lewsnetter_escape] == :markdown
      escape_output(input) { |string| neutralize_markdown(string) }
    end

    private

    def neutralize_markdown(string)
      string.gsub(MARKDOWN_SPECIALS) { |c| "\\#{c}" }.gsub(MARKDOWN_LINE_STARTS) { "#{$1}\\#{$2}" }
    end

    # Strings are escaped; the `{{name}}` placeholder and SafeText pass
    # through; arrays (Liquid prints them joined) are escaped per element.
    def escape_output(input, &block)
      case input
      when CampaignRenderer::SafeText, CampaignRenderer::UnknownVariable then input
      when String then yield(input)
      when Array then input.map { |item| escape_output(item, &block) }
      when Hash then yield(input.to_s)
      else input
      end
    end
  end

  ESCAPING_FILTERS = %w[escape h escape_once].freeze

  # Appends the escaping filter to every `{{ ... }}` output tag in the parsed
  # template, unless the tag opts out with `| raw`.
  def add_escaping_filters!(node)
    if node.is_a?(Liquid::Variable)
      names = Array(node.filters).map { |f| Array(f).first.to_s }
      if names.include?("raw")
        # opted out: leave as is
      elsif (names & ESCAPING_FILTERS).any?
        node.filters << ["lewsnetter_neutralize_markdown", []]
      else
        node.filters << ["lewsnetter_escape", []]
      end
    elsif node.respond_to?(:nodelist) && node.nodelist
      node.nodelist.each { |child| add_escaping_filters!(child) }
    end
  end

  LOOKS_INSIDE_SUBSCRIBER = /\bsubscriber\s*[.\[]/

  # The fields are copied from the plain ones, so both spellings give the same
  # value and get the same escaping. A subscriber's own attribute called
  # "subscriber" wins. Emails that never look inside it aren't touched.
  def add_subscriber_fields!(vars, source)
    return if vars.key?("subscriber") || !LOOKS_INSIDE_SUBSCRIBER.match?(source)
    vars["subscriber"] = SubscriberFields.new(subscriber_fields(vars))
  end

  def subscriber_fields(vars)
    vars.slice(*SubscriberFields::NAMES).merge("attributes" => custom_attributes)
  end

  # Liquid renders unknown variables as empty by default. Lewsnetter's
  # convention is to leave them as `{{name}}` so the author notices.
  # Walk the parsed template's variable references; for any name that
  # isn't already in `vars` (and isn't a Liquid built-in like `forloop`),
  # set vars[name] to an UnknownVariable so it round-trips.
  def fill_unknown_vars_with_literals!(vars, template)
    return unless template.root.respond_to?(:nodelist)
    referenced_names(template.root).each do |name|
      vars[name] = UnknownVariable.new("{{#{name}}}") unless vars.key?(name)
    end
  end

  # Walks the parsed Liquid template and returns the names of variable
  # references that have NO default filter. Those are the ones we want to
  # round-trip as `{{name}}` literals so the author notices the broken
  # template. Variables with a `default:` filter are intentionally left
  # alone — Liquid's default filter handles missing/empty values. Only plain
  # names are kept as literals.
  PLAIN_NAME = /\A[\w-]+\??\z/

  def referenced_names(node, names = Set.new)
    if node.is_a?(Liquid::Variable)
      has_default = Array(node.filters).any? { |f| Array(f).first.to_s == "default" }
      first = node.name
      if !has_default && first.respond_to?(:name) && PLAIN_NAME.match?(first.name.to_s)
        names << first.name
      end
    elsif node.respond_to?(:nodelist) && node.nodelist
      node.nodelist.each { |child| referenced_names(child, names) }
    end
    names
  end

  def string_keyed_variables
    variables.transform_keys(&:to_s)
  end

  def variables
    name = @subscriber.name.to_s.strip
    first, last = name.split(/\s+/, 2)
    identity = @preview_identity || @subscriber

    # Blank fields are nil, not "": Liquid treats "" as true in conditions,
    # so `{% if first_name %}` would pass for a nameless subscriber. nil
    # still prints as empty.
    base = {
      name: name.presence,
      first_name: first.presence,
      last_name: last.presence,
      email: identity.email.to_s,
      external_id: identity.external_id.presence
    }

    custom = custom_attributes.each_with_object({}) do |(k, v), h|
      h[k.to_sym] = v
    end

    # Intercom-style namespaces: {{custom_data.x}} is the subscriber's own
    # custom attribute x, {{company.name}} / {{company.custom_data.x}} its
    # company's. Top-level keys win if an attribute is literally named
    # "custom_data" or "company".
    company = @subscriber.company
    namespaced = {
      custom_data: custom_attributes,
      company: {
        "name" => company&.name.presence,
        "custom_data" => (company&.custom_attributes || {}).to_h
      }
    }

    # The opt-out link goes last: lists exported from another email provider
    # can have an "unsubscribe_url" column, and it must not replace ours.
    own = {unsubscribe_url: SafeText.new(unsubscribe_url)}
    own[:sender_postal_address] = sender_postal_address if sender_postal_address
    base.merge(namespaced).merge(custom).merge(own)
  end

  def custom_attributes = (@subscriber.custom_attributes || {}).to_h

  # This recipient's unsubscribe link: a signed GlobalID for a saved
  # subscriber, a readable `/unsubscribe/preview-only` for the in-memory
  # stand-in that previews and test sends use. Built once, so the link in the
  # email and the one in the List-Unsubscribe header are the same.
  def unsubscribe_url
    @unsubscribe_url ||= UnsubscribeUrlHelper.url_for(subscriber: @subscriber)
  end

  # Inboxes show the first text in the body next to the subject. The
  # preheader goes first, hidden, followed by invisible spacer characters so
  # the body's opening words don't trail after it in the preview.
  PREHEADER_STYLE = "display:none;font-size:1px;color:#ffffff;line-height:1px;" \
    "max-height:0;max-width:0;opacity:0;overflow:hidden;mso-hide:all".freeze
  PREHEADER_SPACER = ("&#847;&zwnj;&nbsp;" * 90).freeze

  def add_preheader(html, preheader)
    return html if preheader.blank?
    return html if !@campaign.body_blocks? && mjml_source.to_s.include?("<mj-preview")

    div = %(<div style="#{PREHEADER_STYLE}" aria-hidden="true">#{ERB::Util.html_escape(preheader)}#{PREHEADER_SPACER}</div>)
    html.sub(/<body\b[^>]*>/i) { |tag| "#{tag}#{div}" }
  end

  TEXT_BLOCKS = %w[p div table tr ul ol blockquote pre section header footer article].freeze
  TEXT_HEADINGS = %w[h1 h2 h3 h4 h5 h6].freeze

  # The text/plain alternative: the email's words in reading order, with
  # paragraph breaks, links as "label (url)", list items as "- item" and
  # images as their alt text. Hidden elements (preheader, honeypot) are left
  # out.
  def html_to_text(html)
    # The depth limit stays on. append_text calls itself for each level, and
    # running out of stack would end the whole send. This raises an ordinary
    # error, so only this one email fails.
    doc = Nokogiri::HTML5(html.to_s, max_attributes: -1)
    doc.css("head, style, script, title").remove
    out = +""
    append_text(doc.at_css("body") || doc, out)
    out.lines.map { |line| tidy_text_line(line) }.join("\n")
      .gsub(/\n{3,}/, "\n\n").strip
  end

  # Collapse spacing, keeping the indent of a nested list item.
  def tidy_text_line(line)
    indent = line[/\A {2,}(?=- )/].to_s
    indent + line.strip.gsub(/[ \t]+/, " ")
  end

  def append_text(node, out)
    node.children.each do |child|
      if child.text?
        out << child.text.gsub(/\s+/, " ")
      elsif child.element? && !hidden_element?(child)
        append_element_text(child, out)
      end
    end
  end

  def append_element_text(el, out)
    case el.name
    when "br" then out << "\n"
    when "hr" then out << "\n\n---\n\n"
    when "img"
      alt = el["alt"].to_s.strip
      out << "[#{alt}]" if alt.present?
    when "a" then out << link_text(el)
    when "li"
      item = +""
      append_text(el, item)
      out << "\n- " << item.strip.gsub(/\s*\n\s*/, "\n  ")
    when *TEXT_HEADINGS
      out << "\n\n"
      append_text(el, out)
      out << "\n\n"
    when *TEXT_BLOCKS
      out << "\n"
      append_text(el, out)
      out << "\n"
    else
      append_text(el, out)
    end
  end

  def link_text(el)
    label = +""
    append_text(el, label)
    label = label.gsub(/\s+/, " ").strip
    href = el["href"].to_s.strip
    target = href.delete_prefix("mailto:")
    return label if href.blank? || href.start_with?("#") || label == href || label == target
    return href if label.empty?

    "#{label} (#{href})"
  end

  def hidden_element?(el)
    el["aria-hidden"] == "true" || el["style"].to_s.match?(/display\s*:\s*none/i)
  end
end
