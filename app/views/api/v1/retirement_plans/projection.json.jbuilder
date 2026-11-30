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
