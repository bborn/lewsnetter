# frozen_string_literal: true

module AI
  # AI a team has bought: one row per payment, with how much of it was used and
  # how much was taken back when the payment was. Written only by AI::Allowance.
  # The database refuses a row that would go below zero.
  class Credit < ApplicationRecord
    self.table_name = "ai_credits"

    LEFT = "amount_micros - used_micros - taken_back_micros"

    belongs_to :team, optional: true

    scope :with_some_left, -> { where("#{LEFT} > 0") }

    def self.left = sum(LEFT).to_i

    def left = amount_micros - used_micros - taken_back_micros
  end
end
