module Signups
  # What the owner sees beside the settings: the pages and the email themselves,
  # from the same templates visitors get, with what is typed right now.
  class Preview
    # A page in a frame can't load its style sheet: a draft isn't on the web.
    # Nothing in it can be pressed, and it is as high as what is on it.
    FRAME = "body{min-height:0} a,button,input,select,textarea,label{pointer-events:none}"

    def initialize(form)
      @form = form
    end

    def to_h
      {
        page: {html: page("show", signup: @form.signups.new), bar: @form.url.delete_prefix("https://")},
        email: {html: email, bar: "Subject: #{@form.confirmation_subject}"},
        done: {html: page("welcome", at_once: !@form.confirmation_required?), bar: @form.redirect_url || "#{@form.url.delete_prefix("https://")}/welcome"}
      }
    end

    private

    def page(name, **assigns)
      style = "#{Look.for(@form.team).css}\n#{FRAME}"
      Signups::PagesController.renderer.render(template: "signups/pages/#{name}", assigns: {form: @form, preview_style: style, **assigns})
    end

    def email
      ConfirmationEmail.new(@form).html("#")
    rescue EmailBlocks::Error => e
      ERB::Util.html_escape("The email can't be shown right now. #{e.message}")
    end
  end
end
