# frozen_string_literal: true

# The chance-of-success section of the planner page: the success rate and
# what it means, in FIRE mode the confident and median-markets years, the
# balance by age at the 10th, 50th and 90th percentiles, what failing paths
# look like, and the plan run through named historical start years.
#
# Formatting only: the figures come from RetirementPlan#outlook_result,
# through RetirementPlan::OutlookCache.
class RetirementPlans::OutlookComponent < ViewComponent::Base
  # Ages shown in the percentile table, besides the first and last.
  TABLE_STEP = 5

  attr_reader :plan, :result, :currency

  def initialize(plan:, result:, currency:)
    @plan = plan
    @result = result
    @currency = currency
  end

  def fire?
    plan.mode == "fire"
  end

  def no_spending?
    result[:status] == :no_retirement_spending
  end

  def flexible?
    result[:flexible]
  end

  def percent(rate, precision: 0)
    helpers.number_to_percentage(rate.to_f * 100, precision: precision)
  end

  def money(amount)
    Money.new(amount, currency).format(precision: 0)
  end

  def success_percent
    (result[:success_rate] * 100).floor
  end

  def target_met?
    result[:success_rate] >= plan.success_target.to_f
  end

  def settings_line
    t("retirement_plans.outlook.settings_line",
      method: t("retirement_plans.outlook.methods.#{result[:method]}"),
      strategy: t("retirement_plans.outlook.strategies.#{result[:withdrawal_strategy]}"))
  end

  # The requested method, when the plan was too long to backtest.
  def fell_back?
    result[:method] != result[:requested_method]
  end

  def definition
    if !flexible?
      t("retirement_plans.outlook.definition.never_runs_out", end_age: plan.end_age)
    elsif plan.spending_floor
      t("retirement_plans.outlook.definition.floor", floor: money(plan.spending_floor))
    else
      t("retirement_plans.outlook.definition.default_floor",
        share: percent(RetirementPlan::Outlook::DEFAULT_FLOOR_SHARE))
    end
  end

  def basis
    t("retirement_plans.outlook.basis.#{result[:method]}",
      count: result[:paths], paths: helpers.number_with_delimiter(result[:paths]),
      first: result[:data_first_year], last: result[:data_last_year])
  end

  def retired_years_line
    t("retirement_plans.outlook.retired_years", count: result[:retired_years],
      from: result[:retirement_age], to: plan.end_age, year: result[:retirement_year])
  end

  def failure_line
    return nil if result[:typical_depletion_age].nil?

    key = flexible? ? "failure_floor" : "failure"
    t("retirement_plans.outlook.#{key}", age: result[:typical_depletion_age], shortfall: money(result[:average_shortfall]))
  end

  def cohort_line(cohort)
    if !cohort[:complete] && cohort[:depletion_age].nil?
      t("retirement_plans.outlook.cohort.incomplete", year: cohort[:start_year], balance: money(cohort[:end_balance]),
        age: cohort[:through_age], through: cohort[:through_year])
    elsif cohort[:depletion_age]
      t("retirement_plans.outlook.cohort.#{flexible? ? 'below_floor' : 'runs_out'}", year: cohort[:start_year], age: cohort[:depletion_age])
    else
      t("retirement_plans.outlook.cohort.lasts", year: cohort[:start_year], balance: money(cohort[:end_balance]), age: cohort[:through_age])
    end
  end

  def assumptions_line
    if result[:method] == "parametric" && plan.custom_returns
      t("retirement_plans.outlook.assumptions_custom",
        return: percent(plan.expected_annual_return, precision: 1), volatility: percent(plan.return_volatility, precision: 1),
        inflation: percent(plan.inflation_rate, precision: 1))
    else
      stats = plan.market_assumptions
      t("retirement_plans.outlook.assumptions",
        stocks: percent(plan.stock_share), fee: percent(plan.annual_fee, precision: 2),
        median: percent(stats.median_return, precision: 1), mean: percent(stats.mean_return, precision: 1),
        volatility: percent(stats.volatility, precision: 1),
        first: result[:data_first_year], last: result[:data_last_year])
    end
  end

  def chart_data
    {
      ages: result[:ages], p10: result[:percentiles][10], p50: result[:percentiles][50], p90: result[:percentiles][90],
      retirement_age: result[:retirement_age], currency: currency
    }
  end

  # Every TABLE_STEP years of age, with the first and last year and the
  # retirement year.
  def table_rows
    ages = result[:ages]
    ages.each_index.select do |i|
      i.zero? || i == ages.size - 1 || (ages[i] % TABLE_STEP).zero? || ages[i] == result[:retirement_age]
    end.map do |i|
      { age: ages[i], p10: result[:percentiles][10][i], p50: result[:percentiles][50][i], p90: result[:percentiles][90][i] }
    end
  end
end
