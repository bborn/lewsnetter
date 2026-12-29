# frozen_string_literal: true

# MJML to HTML. Gives the same HTML as Mjml::Parser, which starts Node for
# every email; EmailBlocks::Compiler keeps one running.
module MjmlCompiler
  # Gmail cuts an email off at 102 KB. This leaves room for inline images.
  MAX_BYTES = 1.megabyte

  SMALLER = "Make it shorter, or link to its images instead of putting them inside the email, then send again."

  # The message is for the author.
  class TooLarge < EmailBlocks::Error; end

  # Bad MJML returns "", or raises when Mjml.raise_render_exception is on, as
  # Mjml::Parser does. Raises EmailBlocks::Worker::Unavailable when the
  # compiler itself is missing, stuck or keeps dying, and TooLarge for MJML
  # over MAX_BYTES or a page over the limit in worker.mjs. Pass `source`, the
  # MJML before anyone's details are filled in, when there are many recipients.
  def self.compile(mjml, source: mjml)
    size = mjml.to_s.bytesize
    raise TooLarge, "This email's MJML is #{size.fdiv(1.megabyte).ceil(1)} MB, and the limit is #{MAX_BYTES / 1.megabyte} MB. #{SMALLER}" if size > MAX_BYTES

    # Node would read stray bytes as U+FFFD; JSON refuses them.
    reply = EmailBlocks::Compiler.call({action: "mjml", mjml: mjml.to_s.scrub, options: options}, source: source)
    raise TooLarge, "This email comes out as a #{reply["megabytes"]} MB page, which is too large to send. #{SMALLER}" if reply["megabytes"]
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
