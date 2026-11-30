require "test_helper"

class RetirementPlan::OutlookTest < ActiveSupport::TestCase
  # 1 January, so the first year is whole.
  AS_OF = Date.new(2026, 1, 1)
  Stream = RetirementPlan::Simulation::Stream
  Year = RetirementPlan::MarketHistory::Year

  def flat_history(years: 60, stocks: 0.0, bonds: 0.0, inflation: 0.0)
    RetirementPlan::MarketHistory.new(Array.new(years) { |i| Year.new(year: 1900 + i, stocks: stocks, bonds: bonds, inflation: inflation) })
  end

  # Born 1961, so retiring now at 65 with an end age of 95 is 30 years.
  def outlook(**overrides)
    RetirementPlan::Outlook.new(**{
      as_of: AS_OF, current_assets: 1_000_000, annual_contribution: 0,
      streams: [ Stream.new(kind: "expense", annual_amount: 40_000, seeded: true) ],
      birth_year: 1961, end_age: 95, method: "historical", withdrawal_strategy: "constant",
      withdrawal_rate: 0.04, stock_share: 0.6, fee: 0, spending_floor: nil, inflation_rate: 0.03,
      parametric_return: 0.05, parametric_volatility: 0.12, seed: 42, paths: 500
    }.merge(overrides))
  end

  test "the plan's retired years are the end age less the retirement age" do
    run = outlook

    assert_equal 2055, run.last_year, "the last funded year is the one before the owner turns 95"
    assert_equal 30, run.retired_years(2026)
    assert_equal 30, run.year_count
    result = run.result(2026)
    assert_equal 30, result[:retired_years]
    assert_equal 94, result[:ages].last
    assert_equal 30, result[:percentiles][50].size
  end

  test "historical takes every start year with a complete window" do
    assert_equal 8, outlook(history: flat_history(years: 10), birth_year: 1931, end_age: 98).path_count, "10 years of history, a 3-year plan"
    assert_equal RetirementPlan::MarketHistory.default.size - 30 + 1, outlook.path_count
  end

  test "a plan longer than the history falls back to the bootstrap" do
    run = outlook(history: flat_history(years: 20))

    assert_equal "historical", run.requested_method
    assert_equal "bootstrap", run.projection_method
    assert_equal 500, run.path_count
  end

  # The classic test: 1,000,000, 40,000 a year rising with inflation, 30
  # years, 60/40 rebalanced yearly, no fee. Checked against the history by a
  # loop of its own; 119 of the 123 windows from 1871 last.
  test "the 4% rule over 30 years at 60/40 lasts in the mid-90s percent of history" do
    history = RetirementPlan::MarketHistory.default
    windows = history.years.each_cons(30).to_a
    lasted = windows.count do |window|
      value = 1_000_000.0
      window.all? do |y|
        next false if value < 40_000 - 0.005

        value = (value - 40_000) * (1 + 0.6 * y.stocks + 0.4 * y.bonds)
      end
    end

    rate = outlook.success_rate(2026)
    assert_in_delta lasted.fdiv(windows.size), rate, 1e-12
    assert_equal [ 119, 123 ], [ lasted, windows.size ] if history.last_year == 2022
    assert_in_delta 0.95, rate, 0.03
  end

  test "a fee lowers the chance of success" do
    assert_operator outlook(fee: 0.01).success_rate(2026), :<, outlook.success_rate(2026)
  end

  # Flat markets: 1,000,000 pays 50,000 a year for 20 years, then nothing
  # for the last 10.
  test "a path that runs short records when, and how much spending went unpaid" do
    run = outlook(history: flat_history, streams: [ Stream.new(kind: "expense", annual_amount: 50_000) ])
    result = run.result(2026)

    assert_equal 0.0, result[:success_rate]
    assert_equal 2046 - 1961, result[:typical_depletion_age]
    assert_in_delta 500_000, result[:average_shortfall], 0.01
    assert_equal 0, result[:ending_balance][50]
  end

  test "a path that lasts has no failure figures and its balances are in today's money" do
    run = outlook(history: flat_history(inflation: 0.05), current_assets: 1_300_000)
    result = run.result(2026)

    assert_equal 1.0, result[:success_rate]
    assert_nil result[:typical_depletion_age]
    assert_nil result[:average_shortfall]
    assert_in_delta 1_260_000, result[:percentiles][50].first, 0.01, "an indexed stream is a constant real amount"
    assert_in_delta 100_000, result[:ending_balance][50], 0.01
  end

  # 10% inflation every year and no real return: a fixed 10,000 a year is
  # 10,000 / 1.1^t in today's money in year t.
  test "a fixed stream shrinks with each path's own inflation" do
    run = outlook(history: flat_history(inflation: 0.10),
                  streams: [ Stream.new(kind: "expense", annual_amount: 10_000, indexed: false) ])
    paid = (0...30).sum { |t| 10_000 / 1.1**t }

    assert_in_delta 1_000_000 - paid, run.result(2026)[:ending_balance][50], 0.01
  end

  test "the parametric method with no volatility grows every path at the compound return, on the plan's inflation" do
    run = outlook(method: "parametric", parametric_return: 0.03, parametric_volatility: 0,
                  streams: [ Stream.new(kind: "expense", annual_amount: 10_000, indexed: false) ])
    value = 1_000_000.0
    30.times { |t| value = (value - 10_000 / 1.03**t) * 1.03 }

    result = run.result(2026)
    assert_equal 500, result[:paths]
    assert_in_delta value, result[:percentiles][10].last, 0.01
    assert_in_delta value, result[:percentiles][90].last, 0.01
  end

  test "the parametric method's median growth is the compound return" do
    growth = outlook(method: "parametric", parametric_return: 0.05, parametric_volatility: 0.15, paths: 4_000).send(:paths).map { |g, _| g[5] }

    assert_in_delta 1.05, growth.sort[growth.size / 2], 0.01
  end

  test "the bootstrap draws the same paths for a seed, in 5-year blocks of whole historical years" do
    history = RetirementPlan::MarketHistory.new(Array.new(40) { |i| Year.new(year: 1900 + i, stocks: i / 100.0, bonds: i / 100.0, inflation: i / 1000.0) })
    a = outlook(method: "bootstrap", history: history, seed: 7).send(:paths)
    b = outlook(method: "bootstrap", history: history, seed: 7).send(:paths)
    c = outlook(method: "bootstrap", history: history, seed: 8).send(:paths)

    assert_equal a, b
    assert_not_equal a, c
    a.first(50).each do |growth, inflation|
      years = growth.map { |g| ((g - 1) * 100).round }
      assert_equal years, inflation.map { |i| ((i - 1) * 1000).round }, "stocks, bonds and inflation of one year stay together"
      years.each_slice(5) { |block| assert_equal block, block.each_index.map { |k| (block.first + k) % 40 } }
    end
  end

  test "the bootstrap's success rate is stable for a seed" do
    assert_equal outlook(method: "bootstrap").success_rate(2026), outlook(method: "bootstrap").success_rate(2026)
  end

  # Flat markets, 1,000,000 and 40,000 of planned spending a year.
  test "a flexible strategy pays at least the floor, and fails only when the floor cannot be paid" do
    # 4% of a shrinking portfolio would drop below the 35,000 floor in year 4.
    run = outlook(history: flat_history, withdrawal_strategy: "percent", spending_floor: 35_000)
    result = run.result(2026)
    assert_equal 0.0, result[:success_rate], "35,000 a year cannot last 30 years at no return"

    run = outlook(history: flat_history, withdrawal_strategy: "percent", spending_floor: 10_000)
    assert_equal 1.0, run.result(2026)[:success_rate]
  end

  test "without a floor a flexible strategy fails below 75% of planned spending" do
    # 30,000 a year (75% of 40,000) for 30 years needs 900,000; a tiny
    # withdrawal rate leaves the floor to set what is paid.
    assert_equal 1.0, outlook(history: flat_history, withdrawal_strategy: "percent", withdrawal_rate: 0.0001, current_assets: 900_000).success_rate(2026)
    assert_equal 0.0, outlook(history: flat_history, withdrawal_strategy: "percent", withdrawal_rate: 0.0001, current_assets: 899_000).success_rate(2026)
    # Spending more early, as VPW does, can leave too little for the floor later.
    assert_equal 0.0, outlook(history: flat_history, withdrawal_strategy: "vpw", current_assets: 900_000).success_rate(2026)
  end

  test "the floor counts income and is never more than the planned spending" do
    streams = [ Stream.new(kind: "expense", annual_amount: 40_000), Stream.new(kind: "income", annual_amount: 30_000) ]
    run = outlook(history: flat_history, withdrawal_strategy: "percent", withdrawal_rate: 0.0001, spending_floor: 100_000,
                  streams: streams, current_assets: 300_000)

    # The floor is capped at 40,000 of spending, 30,000 of it income: 10,000
    # a year from the portfolio lasts.
    assert_equal 1.0, run.success_rate(2026)
  end

  test "the constant strategy fails a path that cannot pay the planned spending" do
    assert_equal 0.0, outlook(history: flat_history, current_assets: 1_199_999).success_rate(2026)
    assert_equal 1.0, outlook(history: flat_history, current_assets: 1_200_000).success_rate(2026)
  end

  test "percentiles are nearest-rank across paths at each year end" do
    history = RetirementPlan::MarketHistory.new(Array.new(12) { |i| Year.new(year: 1900 + i, stocks: i / 100.0, bonds: i / 100.0, inflation: 0) })
    run = outlook(history: history, birth_year: 1931, end_age: 97, streams: []) # a 2-year plan: 11 windows
    ends = (0..10).map { |s| 1_000_000 * (1 + s / 100.0) * (1 + (s + 1) / 100.0) }.sort
    result = run.result(2026)

    assert_in_delta ends[1], result[:percentiles][10].last, 0.01, "the 2nd of 11"
    assert_in_delta ends[5], result[:percentiles][50].last, 0.01, "the 6th of 11"
    assert_in_delta ends[9], result[:percentiles][90].last, 0.01, "the 10th of 11"
  end

  test "no spending in retirement is told apart" do
    assert outlook.spending_in_retirement?(2026)
    assert_not outlook(streams: [ Stream.new(kind: "income", annual_amount: 10_000) ]).spending_in_retirement?(2026)
    assert_not outlook(streams: [ Stream.new(kind: "expense", annual_amount: 10_000, end_year: 2030) ]).spending_in_retirement?(2031)
  end

  # Flat markets, nothing saved yet, 50,000 a year saved and 40,000 a year
  # spent once retired, to 2049: retiring in 2037 has 550,000 for 520,000
  # of spending; 2036 has 500,000 for 560,000.
  test "the FIRE search finds the earliest year reaching the target and the earliest reaching 50%" do
    run = outlook(history: flat_history, current_assets: 0, annual_contribution: 50_000, birth_year: 1990, end_age: 60)

    assert_equal({ confident_year: 2037, median_year: 2037 }, run.search(0.9))
  end

  test "the FIRE search on real history puts the confident year no earlier than the median one" do
    run = outlook(current_assets: 200_000, annual_contribution: 40_000, birth_year: 1990, end_age: 95, method: "bootstrap")
    search = run.search(0.9)

    assert_operator search[:confident_year], :>=, search[:median_year]
    assert_operator run.success_rate(search[:confident_year]), :>=, 0.9
    assert_operator run.success_rate(search[:confident_year] - 1), :<, 0.9 if search[:confident_year] > run.first_year
  end

  test "the FIRE search answers nil when no year gets there" do
    run = outlook(history: flat_history, current_assets: 0, annual_contribution: 0, birth_year: 1990, end_age: 60)

    assert_equal({ confident_year: nil, median_year: nil }, run.search(0.9))
  end

  test "cohorts run the plan with retirement starting in 1929, 1966 and 2000" do
    run = outlook
    cohorts = run.cohorts(2026)

    assert_equal [ 1929, 1966, 2000 ], cohorts.map { |c| c[:start_year] }
    assert cohorts.first(2).all? { |c| c[:complete] }
    history_end = RetirementPlan::MarketHistory.default.last_year
    assert_equal({ complete: false, through_year: history_end, through_age: 65 + history_end - 2000 },
                 cohorts.last.slice(:complete, :through_year, :through_age))
    assert_equal 90, cohorts.second[:depletion_age], "1966 runs the 4% rule out at 90" if history_end == 2022
  end

  test "a cohort whose shifted start falls before the history is left out" do
    # Retiring at 66 in 2092: the plan's first year would be 66 years before 1929.
    run = outlook(birth_year: 2026, end_age: 100, streams: [ Stream.new(kind: "expense", annual_amount: 1, start_year: 2092) ])

    assert_not_includes run.cohorts(2092).map { |c| c[:start_year] }, 1929
  end

  test "the worst start is the window that runs short first" do
    worst = outlook.worst_cohort(2026)

    assert worst[:complete]
    assert_equal 1966, worst[:start_year] if RetirementPlan::MarketHistory.default.last_year == 2022
    assert_not_nil worst[:depletion_age]
  end

  test "a part-year first year takes that part of a year's flows and growth" do
    run = outlook(as_of: Date.new(2026, 7, 2), history: flat_history(stocks: 0.1, bonds: 0.1), streams: [], birth_year: 1961)
    fraction = 183.0 / 365

    assert_in_delta 1_000_000 * 1.1**fraction, run.result(2026)[:percentiles][50].first, 0.01
  end

  test "an unknown method is refused" do
    assert_raises(ArgumentError) { outlook(method: "astrology") }
  end
end
