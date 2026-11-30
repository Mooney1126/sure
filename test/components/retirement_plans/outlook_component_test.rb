require "test_helper"

class RetirementPlans::OutlookComponentTest < ViewComponent::TestCase
  setup do
    @plan = RetirementPlan.new(birth_year: 1980, end_age: 90, mode: "traditional", success_target: BigDecimal("0.9"))
  end

  def result(**overrides)
    {
      status: :ok, method: "historical", requested_method: "historical", withdrawal_strategy: "constant", flexible: false,
      success_definition: :never_runs_out, confident_year: nil, median_year: nil, data_first_year: 1871, data_last_year: 2022,
      retirement_year: 2045, retirement_age: 65, retired_years: 25, first_year: 2026, ages: (46..89).to_a, paths: 128,
      success_rate: 0.996, percentiles: { 10 => [ 1.0 ] * 44, 50 => [ 2.0 ] * 44, 90 => [ 3.0 ] * 44 },
      ending_balance: { 10 => 1000.0, 50 => 500_000.0 }, typical_depletion_age: 84, average_shortfall: 123_456.0,
      cohorts: [ { start_year: 1929, complete: true, depletion_age: nil, end_balance: 250_000.0, through_year: 1972, through_age: 89 },
                 { start_year: 1966, complete: true, depletion_age: 82, end_balance: 0.0, through_year: 2009, through_age: 89 },
                 { start_year: 2000, complete: false, depletion_age: nil, end_balance: 90_000.0, through_year: 2022, through_age: 66 } ],
      worst_cohort: { start_year: 1966, complete: true, depletion_age: 82, end_balance: 0.0, through_year: 2009, through_age: 89 }
    }.merge(overrides)
  end

  def render_outlook(**overrides)
    render_inline(RetirementPlans::OutlookComponent.new(plan: @plan, result: result(**overrides), currency: "USD"))
  end

  test "the success rate is a whole percent rounded down, with what it means and what it is based on" do
    render_outlook

    assert_selector "[data-success-percent='99']", text: "99%"
    assert_text "Share of cases in which the money pays all planned spending to 90."
    assert_text "Tested on 128 periods of market history, 1871–2022."
    assert_selector "[data-retired-years='25']", text: "25 years of retirement, from 65 in 2045 to 90."
  end

  test "failing paths are described by when they run out and the average shortfall" do
    render_outlook

    assert_selector "[data-outlook-failure]", text: /typically runs out at 84, leaving \$123,456/
  end

  test "named cohorts and the worst start read as short lines" do
    render_outlook

    assert_selector "[data-cohort='1929']", text: "1929: the money lasts, with $250,000 left at 89."
    assert_selector "[data-cohort='1966']", text: "1966: the money runs out at 82."
    assert_selector "[data-cohort='2000']", text: "2000: $90,000 at 66 when the record ends in 2022."
    assert_selector "[data-worst-cohort='1966']", text: /Worst start for this plan, 1966: the money runs out at 82\./
  end

  test "a flexible strategy is judged against the floor, and says so" do
    @plan.spending_floor = 30_000
    render_outlook(flexible: true, withdrawal_strategy: "guardrails", success_definition: :spending_floor)

    assert_text "Share of cases in which spending never falls below your floor of $30,000 a year."
    assert_selector "[data-cohort='1966']", text: "1966: spending falls below the floor at 82."

    @plan.spending_floor = nil
    render_outlook(flexible: true, withdrawal_strategy: "vpw", success_definition: :spending_floor)
    assert_text "never falls below 75% of what you planned"
  end

  test "with no spending in retirement there is a message and no success rate" do
    render_outlook(status: :no_retirement_spending)

    assert_selector "[data-outlook-no-spending]"
    assert_no_selector "[data-success-rate]"
  end

  test "in FIRE mode the confident year leads and the median-markets year is labelled as about 50%" do
    @plan.mode = "fire"
    render_outlook(confident_year: 2045, median_year: 2041)

    assert_selector "[data-confident-year='2045']"
    assert_selector "[data-median-year='2041']"
    assert_text "about a 50% chance"

    render_outlook(confident_year: nil, median_year: 2041)
    assert_selector "[data-confident-year='none']"
  end

  test "the percentile table shows every five years of age, the first, the last and the retirement age" do
    render_outlook

    ages = page.all("#retirement-plan-percentiles tbody tr", visible: :all).map { |row| row["data-age"].to_i }
    assert_equal [ 46, 50, 55, 60, 65, 70, 75, 80, 85, 89 ], ages
  end

  test "a plan too long for a backtest says it was simulated instead" do
    render_outlook(method: "bootstrap", requested_method: "historical", paths: 5000)

    assert_selector "[data-outlook-fell-back]"
    assert_text "Across 5,000 simulated markets built from 1871–2022."
  end

  test "an unavailable result says so" do
    render_inline(RetirementPlans::OutlookComponent.new(plan: @plan, result: nil, currency: "USD"))

    assert_selector "[data-outlook-unavailable]"
  end
end
