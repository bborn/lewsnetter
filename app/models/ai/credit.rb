# frozen_string_literal: true

module AI
  # AI a team has bought: one row per payment, with how much of it was used and
  # how much was taken back when the payment was refunded. A refund that comes before
  # its payment makes a row with no amount yet. Written only by AI::Allowance.
  # The database refuses a row that would go below zero.
  class Credit < ApplicationRecord
    self.table_name = "ai_credits"

    LEFT = "amount_micros - used_micros - taken_back_micros"

    belongs_to :team, optional: true

    scope :with_some_left, -> { where("#{LEFT} > 0") }

    def self.left = sum(LEFT).to_i

    # Takes back what was refunded, as far as it wasn't used.
    def take_back = self.taken_back_micros = [refunded_micros, amount_micros - used_micros].min

    def left = amount_micros - used_micros - taken_back_micros
  end
end
