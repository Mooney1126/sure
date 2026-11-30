require "test_helper"

class RetirementPlan::WithdrawalStrategyTest < ActiveSupport::TestCase
  def build(name, rate: 0.04, stocks: 0.6)
    RetirementPlan::WithdrawalStrategy.build(name, withdrawal_rate: rate, stock_share: stocks).tap(&:start)
  end

  test "constant pays the plan's spending whatever the portfolio, and is the one strategy that is not flexible" do
    strategy = build("constant")

    assert_equal 40_000, strategy.amount(portfolio: 1_000_000, need: 40_000, part: 1, remaining: 30)
    assert_equal 40_000, strategy.amount(portfolio: 10, need: 40_000, part: 1, remaining: 29)
    assert_not strategy.flexible?
    assert %w[guardrails percent vpw].all? { |name| build(name).flexible? }
  end

  test "an unknown strategy is refused" do
    assert_raises(ArgumentError) { build("yolo") }
  end

  # Starting at 4% of 1,000,000. The capital-preservation guardrail is 4.8%,
  # the prosperity guardrail 3.2%.
  test "guardrails cut 10% above the upper band, raise 10% below the lower, and carry the change forward" do
    strategy = build("guardrails")
    assert_equal 40_000, strategy.amount(portfolio: 1_000_000, need: 40_000, part: 1, remaining: 30)

    assert_in_delta 40_000, strategy.amount(portfolio: 900_000, need: 40_000, part: 1, remaining: 29), 1e-6, "4.4% is inside the bands"
    assert_in_delta 36_000, strategy.amount(portfolio: 800_000, need: 40_000, part: 1, remaining: 28), 1e-6, "5% is above 4.8%: cut 10%"
    assert_in_delta 36_000, strategy.amount(portfolio: 800_000, need: 40_000, part: 1, remaining: 27), 1e-6, "the cut carries forward: 4.5%"
    assert_in_delta 39_600, strategy.amount(portfolio: 1_200_000, need: 40_000, part: 1, remaining: 26), 1e-6, "3% is below 3.2%: raise 10%"
  end

  test "guardrails make no cut in the last 15 years of the plan" do
    strategy = build("guardrails")
    strategy.amount(portfolio: 1_000_000, need: 40_000, part: 1, remaining: 30)

    assert_in_delta 40_000, strategy.amount(portfolio: 500_000, need: 40_000, part: 1, remaining: 15), 1e-6
    assert_in_delta 36_000, strategy.amount(portfolio: 500_000, need: 40_000, part: 1, remaining: 16), 1e-6
  end

  test "guardrails measure a part-year first year at its full-year rate, and start again for each path" do
    strategy = build("guardrails")
    assert_in_delta 20_000, strategy.amount(portfolio: 1_000_000, need: 20_000, part: 0.5, remaining: 30), 1e-6
    assert_in_delta 40_000, strategy.amount(portfolio: 1_000_000, need: 40_000, part: 1, remaining: 29), 1e-6, "4% is the start rate, not a raise"

    strategy.amount(portfolio: 500_000, need: 40_000, part: 1, remaining: 28)
    strategy.start
    assert_equal 1.0, strategy.multiplier
  end

  test "percent takes the plan's withdrawal rate of the portfolio, and a share of it in a part year" do
    strategy = build("percent", rate: 0.04)

    assert_in_delta 40_000, strategy.amount(portfolio: 1_000_000, need: 99_999, part: 1, remaining: 30), 1e-6
    assert_in_delta 10_000, strategy.amount(portfolio: 1_000_000, need: 99_999, part: 0.25, remaining: 30), 1e-6
    assert_equal 0, strategy.amount(portfolio: -5, need: 1, part: 1, remaining: 1)
  end

  # Bogleheads VPW: PMT(rate, years, -1, 0, type: 1). At 60/40 the rate is
  # 0.6 * 5% + 0.4 * 1.9% = 3.76%.
  test "vpw pays an annuity due over the years left, all of it in the last year" do
    strategy = build("vpw", stocks: 0.6)
    r = 0.0376
    pmt = ->(n) { r / ((1 + r) * (1 - (1 + r)**-n)) }

    assert_in_delta pmt.call(30), strategy.rate(30), 1e-12
    assert_in_delta 0.0544, strategy.rate(30), 0.0005, "about 5.4% with 30 years to go"
    assert_operator strategy.rate(10), :>, strategy.rate(30)
    assert_equal 1.0, strategy.rate(1)
    assert_in_delta 1_000_000 * pmt.call(20), strategy.amount(portfolio: 1_000_000, need: 0, part: 1, remaining: 20), 1e-6
  end

  test "vpw with no expected return spreads the portfolio evenly" do
    strategy = RetirementPlan::WithdrawalStrategy::Vpw.new(0)
    strategy.instance_variable_set(:@return, 0.0)

    assert_in_delta 0.1, strategy.rate(10), 1e-12
  end
end
