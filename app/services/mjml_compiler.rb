# frozen_string_literal: true

# MJML to HTML. Gives the same HTML as Mjml::Parser, which starts Node for
# every email; this asks the one process EmailBlocks::Worker keeps running.
module MjmlCompiler
  # Gmail cuts an email off at 102 KB. This leaves room for inline images.
  MAX_BYTES = 1.megabyte

  class TooLarge < EmailBlocks::Error; end

  # Bad MJML returns "", or raises when Mjml.raise_render_exception is on, as
  # Mjml::Parser does. Raises EmailBlocks::Worker::Unavailable when the
  # compiler itself is missing, stuck or keeps dying, and TooLarge for MJML
  # over MAX_BYTES or a page over the limit in worker.mjs.
  def self.compile(mjml)
    size = mjml.to_s.bytesize
    raise TooLarge, "The MJML is #{size.fdiv(1.megabyte).ceil(1)} MB. The limit is #{MAX_BYTES / 1.megabyte} MB." if size > MAX_BYTES

    # Node would read stray bytes as U+FFFD; JSON refuses them.
    reply = EmailBlocks::Worker.instance.call(action: "mjml", mjml: mjml.to_s.scrub, options: options)
    raise TooLarge, "The MJML makes a #{reply["megabytes"]} MB page, which is too large to send." if reply["megabytes"]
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
