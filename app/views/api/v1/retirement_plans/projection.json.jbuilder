# frozen_string_literal: true

# Money is in the family's currency; rates and progress are fractions.
number = ->(value) { value&.to_f }
plan = @report.plan
projection = @report.projection

json.as_of @report.as_of.iso8601
json.currency plan.user.family.currency
json.persisted plan.persisted?
json.mode plan.mode

json.fi_number number.call(projection.fi_number)
json.progress number.call(projection.progress)
json.financially_independent projection.financially_independent?
json.current_assets number.call(projection.current_assets)
json.annual_living_costs number.call(projection.annual_living_costs)
json.annual_expenses number.call(projection.annual_expenses)
json.annual_income number.call(projection.annual_income)
json.effective_savings_rate number.call(projection.effective_savings_rate)
json.annual_contribution number.call(projection.annual_contribution)
json.unconverted_account_count @report.unconverted_account_count
json.unconverted_stream_count @report.unconverted_stream_count

solution = @report.solution
json.fire_solution solution && {
  retirement_year: solution.retirement_year,
  retirement_age: solution.retirement_age,
  depletion_age: solution.depletion_age
}

simulation = @report.simulation
if simulation
  json.simulation do
    json.retirement_year simulation.retirement_year
    json.survives simulation.survives?
    json.depletion_year simulation.depletion_year
    json.depletion_age simulation.depletion_age
    json.rows simulation.rows do |row|
      json.year row.year
      json.age row.age
      json.start_value number.call(row.start_value)
      json.contribution number.call(row.contribution)
      json.withdrawal number.call(row.withdrawal)
      json.growth number.call(row.growth)
      json.end_value number.call(row.end_value)
      json.end_value_real number.call(row.end_value_real)
    end
  end
else
  json.simulation nil
end

json.milestones @report.milestones do |milestone|
  json.key milestone.key
  json.year milestone.year
  json.age milestone.age
  json.reached_already milestone.reached_already
end

monte_carlo = @monte_carlo
if monte_carlo
  json.monte_carlo do
    json.retirement_year monte_carlo[:retirement_year]
    # percentiles[pNN][i] is the end of year first_year + i, in today's money.
    json.first_year @report.as_of.year
    json.paths monte_carlo[:paths]
    json.volatility number.call(monte_carlo[:volatility])
    json.success_target number.call(monte_carlo[:success_target])
    json.success_rate number.call(monte_carlo[:success_rate])
    json.stress_success_rate number.call(monte_carlo[:stress_success_rate])
    json.percentiles(monte_carlo[:percentiles].to_h { |p, values| [ "p#{p}", values.map { |v| number.call(v) } ] })
    json.confident_year monte_carlo[:confident_year]
    json.heatmap monte_carlo[:heatmap]
  end
else
  json.monte_carlo nil
end

# The chance-of-success projection (RetirementPlan#outlook_result). Money is
# in today's money; ages[i] and each percentiles series' i-th value are the
# end of year first_year + i.
outlook = @outlook
if outlook
  assumptions = plan.market_assumptions
  ok = outlook[:status] == :ok
  json.outlook do
    json.status outlook[:status].to_s
    json.set! :method, outlook[:method]
    json.requested_method outlook[:requested_method]
    json.withdrawal_strategy outlook[:withdrawal_strategy]
    json.success_definition outlook[:success_definition].to_s
    json.success_target number.call(plan.success_target)
    json.retirement_year outlook[:retirement_year]
    json.retirement_age ok ? outlook[:retirement_age] : nil
    json.retired_years ok ? outlook[:retired_years] : nil
    json.confident_year outlook[:confident_year]
    json.median_year outlook[:median_year]
    json.paths ok ? outlook[:paths] : nil
    json.success_rate ok ? number.call(outlook[:success_rate]) : nil
    json.success_percent ok ? (outlook[:success_rate] * 100).floor : nil
    json.first_year ok ? outlook[:first_year] : nil
    json.ages ok ? outlook[:ages] : []
    json.percentiles(ok ? outlook[:percentiles].to_h { |p, values| [ "p#{p}", values ] } : {})
    json.ending_balance(ok ? outlook[:ending_balance].to_h { |p, value| [ "p#{p}", value ] } : nil)
    json.typical_depletion_age ok ? outlook[:typical_depletion_age] : nil
    json.average_shortfall ok ? outlook[:average_shortfall] : nil
    json.cohorts ok ? outlook[:cohorts] : []
    json.worst_cohort ok ? outlook[:worst_cohort] : nil
    json.assumptions do
      json.stock_share number.call(plan.stock_share)
      json.annual_fee number.call(plan.annual_fee)
      json.custom_returns plan.custom_returns
      json.median_real_return assumptions.median_return.round(4)
      json.mean_real_return assumptions.mean_return.round(4)
      json.volatility assumptions.volatility.round(4)
      json.inflation assumptions.inflation.round(4)
      json.data_first_year outlook[:data_first_year]
      json.data_last_year outlook[:data_last_year]
    end
  end
else
  json.outlook nil
end
