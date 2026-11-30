# frozen_string_literal: true

# Rates are fractions (0.04 is 4%), as the plan stores them.
rate = ->(value) { value&.to_f }

json.id plan.id
# false while the plan carries the defaults and has never been saved.
json.persisted plan.persisted?
json.lock_version client_setting&.lock_version || 0
json.currency plan.user.family.currency

json.safe_withdrawal_rate rate.call(plan.safe_withdrawal_rate)
json.expected_annual_return rate.call(plan.expected_annual_return)
json.savings_rate rate.call(plan.savings_rate)
json.retirement_date plan.retirement_date&.iso8601
json.birth_year plan.birth_year
json.end_age plan.end_age
json.inflation_rate rate.call(plan.inflation_rate)
json.mode plan.mode
json.return_volatility rate.call(plan.return_volatility)
json.success_target rate.call(plan.success_target)
json.streams_seeded_on plan.streams_seeded_on&.iso8601

# The chance-of-success projection's settings.
json.projection_method plan.projection_method
json.stock_share rate.call(plan.stock_share)
json.annual_fee rate.call(plan.annual_fee)
json.withdrawal_strategy plan.withdrawal_strategy
json.spending_floor plan.spending_floor&.to_f
json.custom_returns plan.custom_returns
# What the year-by-year planner grows at: expected_annual_return and
# return_volatility when custom_returns, otherwise derived from the mix.
json.effective_expected_return rate.call(plan.effective_expected_return)
json.effective_return_volatility rate.call(plan.effective_return_volatility)

json.streams plan.persisted? ? plan.streams.order(:created_at, :id) : [], partial: "api/v1/retirement_plans/stream", as: :stream
json.funding_account_ids plan.persisted? ? plan.funding_links.order(:created_at, :account_id).pluck(:account_id) : []

json.client_settings do
  json.schema_version client_setting&.schema_version || RetirementPlan::ClientSetting::CURRENT_SCHEMA_VERSION
  json.settings client_setting&.settings || {}
end

json.created_at plan.created_at&.iso8601
json.updated_at plan.updated_at&.iso8601
