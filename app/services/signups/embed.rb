module Signups
  # The code an owner pastes into their own site: a plain HTML form that posts to
  # the form's page. The visitor goes on there, in a new tab.
  #
  # Site builders change what is pasted, so the code has no script, no <style>,
  # no ids and no { } that Shopify would read. All it loads is a picture of one
  # pixel, which counts views and which the form does without. It opens a new tab because Wix puts pasted code in a frame, and our
  # pages can't be shown in one. docs/signup-forms.md lists what each does to it.
  #
  #   card    The look of the team's brand kit, written into each tag.
  #   plain   No look at all: the site's own fonts and boxes.
  class Embed
    STYLES = %w[card plain].freeze

    class << self
      # The words a visitor read, when they come from pasted code, nil when the
      # note isn't ours. The code can be years old, and says other things than
      # the form does now.
      def words(note, form)
        form_id, words = verifier.verified(note.to_s)
        words if form_id == form.id
      end

      def verifier = Rails.application.message_verifier(:signup_embed)
    end

    # What is on the web is what is saved, not what somebody is typing.
    def initialize(form, style)
      @form = form.changed? ? SignupForm.find(form.id) : form
      @card = style == "card"
      @look = Look.for(@form.team) if @card
    end

    def html
      page = Signups::PagesController.renderer.render(partial: "signups/embed/form", formats: [:html], locals: {form: @form, embed: self})
      page.lines.map(&:rstrip).reject(&:empty?).join("\n").gsub("{", "&#123;").gsub("}", "&#125;")
    end

    def note = self.class.verifier.generate([@form.id, @form.wording])

    # style="" for one part of the card. The plain one only gets what it needs
    # to be a form at all.
    def style(part)
      (@card ? card : PLAIN_PARTS)[part]
    end

    PLAIN_PARTS = {
      group: "border:0;margin:0 0 1em;padding:0;min-width:0",
      label: "display:block;margin:0 0 1em",
      pick: "display:block;margin:0 0 .3em",
      box: "display:block;width:100%;max-width:100%;box-sizing:border-box;margin:.3em 0 0",
      tick: "display:inline-block;width:auto;margin:0 .5em 0 0"
    }.freeze

    private

    def card
      @parts ||= begin
        body = @look[:body_font]
        {
          form: "box-sizing:border-box;max-width:480px;margin:0 auto;padding:28px;background:#{@look[:paper]};border:1px solid #{@look[:line]};border-radius:10px;font:16px/1.5 #{body};color:#{@look[:ink]};text-align:left",
          heading: "margin:0 0 10px;padding:0;font:#{@look[:heading_weight]} 26px/1.2 #{@look[:heading_font]};color:#{@look[:ink]}",
          text: "margin:0 0 14px;padding:0;font:16px/1.5 #{body};color:#{@look[:ink]}",
          group: "border:0;margin:0 0 14px;padding:0;min-width:0;font:16px/1.5 #{body}",
          label: "display:block;margin:0 0 14px;padding:0;font:700 13px/1.5 #{body};color:#{@look[:ink]}",
          optional: "font-weight:400;color:#{@look[:quiet]}",
          pick: "display:block;margin:0;padding:4px 0;font:400 16px/1.5 #{body};color:#{@look[:ink]}",
          box: "display:block;box-sizing:border-box;width:100%;max-width:100%;height:auto;margin:5px 0 0;padding:11px 12px;border:1px solid #{@look[:field]};border-radius:#{@look[:field_radius]};background:#fff;color:#18181b;font:16px/1.3 #{body}",
          tick: "display:inline-block;width:18px;height:18px;margin:0 8px 0 0;vertical-align:-3px;accent-color:#{@look[:primary]}",
          button: "display:block;box-sizing:border-box;width:100%;margin:0;padding:13px 24px;border:0;border-radius:#{@look[:radius]};background:#{@look[:primary]};color:#{@look[:on_primary]};font:700 16px/1.25 #{body};cursor:pointer",
          small: "margin:12px 0 0;padding:0;font:13px/1.5 #{body};color:#{@look[:quiet]}"
        }
      end
    end
  end
end
