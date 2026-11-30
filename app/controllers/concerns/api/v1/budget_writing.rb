# frozen_string_literal: true

# Shared by the budget write endpoints: who may change a budget, and how an
# amount from the request is read.
module Api::V1::BudgetWriting
  extend ActiveSupport::Concern

  class InvalidParamError < StandardError; end

  private

    def ensure_write_scope
      authorize_scope!(:write)
    end

    # A read-only BudgetShare lets the caller read the budget, not change it.
    def ensure_budget_editable!(budget)
      return true if budget.editable_by?(current_resource_owner)

      render_json({ error: "forbidden", message: "You do not have permission to change this budget" }, status: :forbidden)
      false
    end

    # A non-negative decimal, or nil when the key was not sent.
    def amount_param(container, key)
      return nil unless container.key?(key)

      raw = container[key]
      amount = BigDecimal(raw.to_s, exception: false) unless raw.is_a?(Array) || raw.is_a?(Hash) || raw.to_s.strip.empty?
      raise InvalidParamError, "#{key} must be a number of at least 0" if amount.nil? || !amount.finite? || amount.negative?

      amount
    end
end
