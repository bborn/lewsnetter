module Signups
  # The one email a form sends: "press the button and you're on the list". The
  # words are the owner's. Nothing the visitor typed is in it, because anybody
  # can type anything beside somebody else's address.
  #
  # It has the look of the team's block emails, no unsubscribe link (there is
  # nothing to leave yet), and no open or click tracking.
  class ConfirmationEmail
    HEADING = "One click to confirm"
    REFUSE = "I didn't ask for this"
    # Stands in for the link while the email is built, so it's built once for everybody.
    LINK = "https://link.invalid/confirm"

    def initialize(form)
      @form = form
    end

    def subject = @form.confirmation_subject

    def html(url) = EmailBlocks.compile_doc(doc, team: @form.team, subject: subject).html.gsub(LINK, ERB::Util.html_escape(url))

    def text(url)
      [HEADING, @form.confirmation_message, "#{@form.confirmation_button}:\n#{url}", ignore, "#{REFUSE}:\n#{url}/stop", sender_line].compact.join("\n\n")
    end

    private

    def ignore
      "The button works for 7 days. If you ignore this email, you won't be added#{" to #{@form.public_name}" if @form.public_name}."
    end

    def brand = @brand ||= EmailBlocks.brand_for(@form.team)

    def sender_line = brand.values_at(:name, :address).compact_blank.join(" · ").presence

    def doc
      words = @form.confirmation_message.split(/\n{2,}/).map { "<p>#{ERB::Util.html_escape(it).gsub("\n", "<br>")}</p>" }.join
      blocks = [
        block("logo", {"href" => ""}, {"align" => "left", "padTop" => 34, "padBottom" => 10}),
        block("heading", {"text" => HEADING, "level" => 2}, {"padTop" => 12}),
        block("text", {"text" => words}, {"padBottom" => 10}),
        block("button", {"text" => @form.confirmation_button, "href" => LINK}),
        block("text", {"text" => "<p>#{ERB::Util.html_escape(ignore)}<br><a href=\"#{LINK}/stop\">#{ERB::Util.html_escape(REFUSE)}</a></p>"}, {"size" => 13, "color" => "muted", "padTop" => 0, "padBottom" => 34})
      ]
      blocks << block("text", {"text" => "<p>#{ERB::Util.html_escape(sender_line)}</p>"}, {"size" => 12, "color" => "muted", "align" => "center", "bg" => "canvas", "padTop" => 16, "padBottom" => 28}) if sender_line
      {"v" => 1, "blocks" => blocks.each_with_index.map { |one, index| {"id" => "part#{index}", **one} }}
    end

    def block(type, props, style = {}) = {"type" => type, "props" => props, "style" => style, "mobile" => {}}
  end
end
