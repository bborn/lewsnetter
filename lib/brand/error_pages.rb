# frozen_string_literal: true

module Brand
  # Serves the static error pages in public/ (404.html, 422.html, 500.html)
  # with this install's name, logo and icon put in. The files stay plain HTML
  # that needs nothing from the app, and go out untouched when no brand is set.
  class ErrorPages
    WORDMARK = %r{<span class="brand">.*?</span>\s*<span class="accent-dot"[^>]*></span>}m

    def initialize(public_path)
      @app = ActionDispatch::PublicExceptions.new(public_path)
    end

    def call(env)
      status, headers, body = @app.call(env)
      type = headers["content-type"].to_s
      return [status, headers, body] unless type.start_with?("text/html") && body.respond_to?(:map)

      page = rebrand(body.map(&:to_s).join)
      [status, headers.merge("content-length" => page.bytesize.to_s), [page]]
    end

    private

    def rebrand(page)
      page = page.sub(WORDMARK) { logo } if Brand.logo
      page = page.sub("</head>") { "#{icon}</head>" } if Brand.icon || Brand.custom_name?
      Brand.custom_name? ? page.gsub(DEFAULT_NAME) { h(Brand.name) } : page
    end

    def logo
      <<~HTML.strip
        <picture>
          <source srcset="#{h(Brand.logo_dark)}" media="(prefers-color-scheme: dark)">
          <img src="#{h(Brand.logo)}" alt="#{h(Brand.name)}" style="display: block; height: 1.5rem; width: auto;">
        </picture>
      HTML
    end

    def icon
      %(<link rel="icon" href="#{h(Brand.icon || "data:,")}">)
    end

    def h(text) = ERB::Util.html_escape(text)
  end
end
