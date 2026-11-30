# A plan's chance-of-success result (RetirementPlan#outlook_result), cached
# under a digest of every input the run reads.
#
# The run is computed inline, on the planner's own lazy frame request and on
# the API's projection request, rather than in a background job, so the
# cache can be best-effort: a store that is per-process or null (as in
# development) just runs it again.
class RetirementPlan::OutlookCache
  # Part of the key: raise it when the result's shape or the engine changes,
  # so a result cached by older code is not read back.
  VERSION = 1
  EXPIRES_IN = 1.day

  SETTINGS = %w[mode retirement_date birth_year end_age expected_annual_return inflation_rate savings_rate
                safe_withdrawal_rate return_volatility success_target projection_method stock_share annual_fee
                withdrawal_strategy spending_floor custom_returns].freeze

  class << self
    # Nil, and nothing cached, when the plan has nothing to run.
    def fetch(plan, as_of:)
      Rails.cache.fetch(key(plan, as_of: as_of), expires_in: EXPIRES_IN, skip_nil: true) do
        plan.outlook_result(as_of: as_of)
      end
    end

    # Every input the run reads, so a changed setting, stream, balance,
    # spending figure or market history is a new key. Streams enter as the
    # run reads them, converted at `as_of`'s stored rate.
    def key(plan, as_of:)
      projection = plan.projection(as_of: as_of)
      fingerprint = {
        paths: RetirementPlan::Outlook::PATHS, seed: plan.monte_carlo_seed, as_of: as_of.iso8601,
        settings: plan.attributes.slice(*SETTINGS),
        income: projection.annual_income, expenses: projection.annual_expenses,
        funding: projection.current_assets,
        history: RetirementPlan::MarketHistory.default.digest,
        streams: plan.converted_streams(as_of: as_of).map(&:to_h).sort_by(&:to_json)
      }
      "retirement_plan/outlook/v#{VERSION}/#{Digest::SHA256.hexdigest(fingerprint.to_json)}"
    end
  end
end
