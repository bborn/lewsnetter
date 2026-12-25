# Removes HTML from plain-text columns when a record is saved.
#
# Some values (company names, for one) are substituted into campaign bodies
# as Liquid variables, and the renderer cannot escape them without breaking
# templates that already use `| escape` or that hold HTML on purpose. So the
# values are cleaned where they are written, before validation, whichever
# path wrote them (UI, API, rake tasks, Avo).
#
#   class Company < ApplicationRecord
#     include StripsHtml
#     strips_html :name
#   end
#
# Tags are dropped and entities are decoded once. Any `<` or `>` left
# afterwards (for example from an input like `&lt;a href=...&gt;`) is removed
# too, so the stored value can't form a tag when it is later printed raw.
# Markdown links and images, `[text](url)` and `![alt](url)`, are reduced to
# their text because Markdown campaign bodies are rendered after the value is
# substituted. Plain brackets and parentheses, as in "Smith [London]" or
# "Acme (UK)", are kept.
#
# Writes that skip callbacks (insert_all, update_columns, update_all) skip
# this too; use {StripsHtml.sanitize} for those.
module StripsHtml
  extend ActiveSupport::Concern

  MARKDOWN_LINK = /!?\[([^\[\]]*)\]\((?:[^()\s]|\([^()\s]*\))*(?:\s+"[^"]*")?\)/

  def self.sanitize(value)
    return value unless value.is_a?(String)
    text = Loofah.fragment(value).text(encode_special_chars: false).delete("<>")
    nil while text.gsub!(MARKDOWN_LINK, '\1')
    text.squish
  end

  class_methods do
    def strips_html(*attributes)
      before_validation do
        attributes.each do |attribute|
          value = self[attribute]
          self[attribute] = StripsHtml.sanitize(value) if value.is_a?(String)
        end
      end
    end
  end
end
