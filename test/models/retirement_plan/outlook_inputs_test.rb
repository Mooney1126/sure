require "test_helper"

# What a plan's chance-of-success run is built from, and the result it gives.
class RetirementPlan::OutlookInputsTest < ActiveSupport::TestCase
  AS_OF = Date.new(2026, 3, 15)

  setup do
    @family = families(:dylan_family)
    @member = users(:family_member)
    RetirementPlan.where(user: @member).delete_all
    AccountShare.where(user: @member).delete_all
    account = Account.create!(family: @family, owner: @member, accountable: Depository.new,
                              name: "Checking #{SecureRandom.hex(3)}", currency: "USD", balance: 900_000)
    Balance.create!(account: account, date: AS_OF, balance: 900_000, currency: "USD")
    @plan = RetirementPlan.create!(user: @member, birth_year: 1965, end_age: 95, retirement_date: Date.new(2030, 1, 1))
    @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 36_000, source: "seeded_living_costs")
  end

  test "the run is built from the plan's settings, assets and streams, seeded by the plan" do
    @plan.update!(projection_method: "bootstrap", withdrawal_strategy: "vpw", stock_share: 0.8, annual_fee: 0.002)
    run = @plan.outlook(as_of: AS_OF)

    assert_equal "bootstrap", run.projection_method
    assert run.flexible?
    assert_equal @plan.monte_carlo_seed, run.seed
    assert_equal 2059, run.last_year, "the year before the owner turns 95"
  end

  test "a traditional plan's result is for its retirement year, with the off-by-one fixed" do
    result = @plan.outlook_result(as_of: AS_OF)

    assert_equal :ok, result[:status]
    assert_equal [ 2030, 65, 30 ], result.values_at(:retirement_year, :retirement_age, :retired_years)
    assert_equal :never_runs_out, result[:success_definition]
    assert_nil result[:confident_year]
    assert_operator result[:success_rate], :>, 0.5
    assert_equal [ 1929, 1966, 2000 ], result[:cohorts].map { |c| c[:start_year] }
    assert_not_nil result[:worst_cohort]
    assert_equal result[:ages].size, result[:percentiles][50].size
  end

  test "with no spending once retired there is no success rate, only the reason" do
    @plan.streams.update_all(end_year: 2029)

    result = @plan.outlook_result(as_of: AS_OF)
    assert_equal :no_retirement_spending, result[:status]
    assert_nil result[:success_rate]
    assert_nil result[:percentiles]
  end

  test "a flexible strategy is judged against the spending floor" do
    @plan.update!(withdrawal_strategy: "guardrails")

    assert_equal :spending_floor, @plan.outlook_result(as_of: AS_OF)[:success_definition]
  end

  test "in FIRE mode the result is for the confident year, with the median-markets year beside it" do
    @plan.update!(mode: "fire", success_target: BigDecimal("0.85"))
    RetirementPlan::Outlook.any_instance.expects(:search).with(BigDecimal("0.85")).returns(confident_year: 2031, median_year: 2028)

    result = @plan.outlook_result(as_of: AS_OF)
    assert_equal [ 2031, 2028, 2031 ], result.values_at(:confident_year, :median_year, :retirement_year)
  end

  test "in FIRE mode with no confident year the result is for the median-markets year, else the last year" do
    @plan.update!(mode: "fire")
    RetirementPlan::Outlook.any_instance.stubs(:search).returns(confident_year: nil, median_year: 2040)
    assert_equal 2040, @plan.outlook_result(as_of: AS_OF)[:retirement_year]

    RetirementPlan::Outlook.any_instance.stubs(:search).returns(confident_year: nil, median_year: nil)
    assert_equal 2059, @plan.outlook_result(as_of: AS_OF)[:retirement_year]
  end

  test "the traditional mode never searches" do
    RetirementPlan::Outlook.any_instance.expects(:search).never

    @plan.outlook_result(as_of: AS_OF)
  end

  test "an unsaved plan, one with no years, or retiring at the end age has no result" do
    assert_nil RetirementPlan.new(user: users(:family_admin), birth_year: 1980, retirement_date: Date.new(2045, 1, 1)).outlook_result(as_of: AS_OF)

    @plan.update!(birth_year: 1931)
    assert_nil @plan.outlook_result(as_of: AS_OF), "the plan ended in 2025"

    @plan.update!(birth_year: 1965, retirement_date: Date.new(2060, 1, 1))
    assert_nil @plan.outlook_result(as_of: AS_OF), "retiring the year the owner turns 95 leaves no retired year"
  end

  test "the parametric method uses the mix's history, or the plan's own returns when it keeps them" do
    @plan.update!(projection_method: "parametric")
    stats = @plan.market_assumptions
    assert_in_delta stats.median_return, @plan.outlook(as_of: AS_OF).instance_variable_get(:@parametric_return), 1e-12

    @plan.update!(expected_annual_return: BigDecimal("0.08"))
    assert_in_delta 1.08 / 1.03 - 1, @plan.outlook(as_of: AS_OF).instance_variable_get(:@parametric_return), 1e-9
  end

  # A full run for a long plan must stay quick enough for a lazy frame.
  test "a 65-year FIRE plan computes in well under two seconds" do
    @plan.update!(birth_year: 1996, mode: "fire", projection_method: "bootstrap", withdrawal_strategy: "guardrails")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = @plan.outlook_result(as_of: AS_OF)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal :ok, result[:status]
    assert_operator elapsed, :<, 2.0
  end
end
