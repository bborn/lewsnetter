class Company < ApplicationRecord
  include StripsHtml

  # 🚅 add concerns above.

  # `name` is printed into campaign bodies as {{company.name}}, so it is kept
  # free of HTML. external_id / intercom_id are identifiers, never printed.
  strips_html :name

  # 🚅 add attribute accessors above.

  belongs_to :team
  # 🚅 add belongs_to associations above.

  has_many :subscribers, dependent: :nullify
  # 🚅 add has_many associations above.

  # 🚅 add has_one associations above.

  # 🚅 add scopes above.

  validates :name, presence: true
  # 🚅 add validations above.

  # 🚅 add callbacks above.

  # 🚅 add delegations above.

  # 🚅 add methods above.
end
