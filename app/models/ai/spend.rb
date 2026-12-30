# frozen_string_literal: true

module AI
  # What one call to the model cost a team, and what paid for it: the team's
  # monthly amount, AI it bought, or nothing (`over`: a request that was running
  # when both ran out). One row per RubyLLM usage row, written by AI::Allowance
  # and never changed.
  class Spend < ApplicationRecord
    self.table_name = "ai_spends"

    belongs_to :team, optional: true

    # What the monthly amounts have to cover.
    def self.unbought = sum("monthly_micros + over_micros").to_i

    def self.total = sum("monthly_micros + bought_micros + over_micros").to_i

    def readonly? = persisted?
  end
end
