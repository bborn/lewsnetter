# frozen_string_literal: true

# MJML to HTML. Gives the same HTML as Mjml::Parser, which starts Node for
# every email; this asks the one process EmailBlocks::Worker keeps running.
module MjmlCompiler
  # Bad MJML returns "", or raises when Mjml.raise_render_exception is on, as
  # Mjml::Parser does. Raises EmailBlocks::Worker::Unavailable when the
  # compiler itself is missing, stuck or keeps dying.
  def self.compile(mjml)
    # Node would read stray bytes as U+FFFD; JSON refuses them.
    reply = EmailBlocks::Worker.instance.call(action: "mjml", mjml: mjml.to_s.scrub, options: options)
    if (problem = reply["invalid"])
      raise Mjml::Parser::ParseError, problem if Mjml.raise_render_exception
      return ""
    end
    Mjml.logger.warn(reply["warnings"].join("\n")) if reply["warnings"].any?
    reply.fetch("html")
  end

  def self.options
    {beautify: Mjml.beautify, minify: Mjml.minify, validationLevel: Mjml.validation_level, fonts: Mjml.fonts}.compact
  end
  private_class_method :options
end
