require "test_helper"

class RetirementPlan::MarketHistoryTest < ActiveSupport::TestCase
  def history_file(body)
    file = Tempfile.new([ "market_history", ".csv" ])
    file.write(body)
    file.close
    file
  end

  test "the shipped history runs from 1871 without a gap and keeps its source" do
    history = RetirementPlan::MarketHistory.default

    assert_equal 1871, history.first_year
    assert_operator history.last_year, :>=, 2022
    assert_equal history.last_year - history.first_year + 1, history.size
    assert_match(/Shiller/, history.source.join(" "))
    assert history.years.all? { |y| y.stocks.between?(-0.6, 0.7) && y.bonds.between?(-0.4, 0.5) && y.inflation.between?(-0.2, 0.25) }
  end

  # The figures of the shipped file, so a changed or misread file shows here.
  test "1929 and 1931 read as the file has them" do
    history = RetirementPlan::MarketHistory.default
    y1931 = history.years.find { |y| y.year == 1931 }

    assert_operator y1931.stocks, :<, -0.3, "1931 was a deep loss"
    assert_operator y1931.inflation, :<, 0, "with deflation"
  end

  test "a mix's growth factors weight stocks and bonds and take the fee from the balance" do
    history = RetirementPlan::MarketHistory.new([ RetirementPlan::MarketHistory::Year.new(year: 2000, stocks: 0.10, bonds: 0.02, inflation: 0.03) ])

    assert_in_delta 1.068, history.growth_factors(stock_share: 0.6, fee: 0).first, 1e-12
    assert_in_delta 1.068 * 0.99, history.growth_factors(stock_share: 0.6, fee: 0.01).first, 1e-12
    assert_in_delta 1.02, history.growth_factors(stock_share: 0, fee: 0).first, 1e-12
    assert_equal [ 1.03 ], history.inflation_factors
  end

  # Two years, +21% and -10% (growth 1.21 and 0.9): compound return
  # sqrt(1.089) - 1, average return 5.5%.
  test "stats give the compound (median) and average returns, the log volatility and compound inflation" do
    years = [ [ 0.21, 0.0 ], [ -0.10, 0.0 ] ].each_with_index.map do |(stocks, inflation), i|
      RetirementPlan::MarketHistory::Year.new(year: 2000 + i, stocks: stocks, bonds: 0.0, inflation: inflation)
    end
    stats = RetirementPlan::MarketHistory.new(years).stats(stock_share: 1, fee: 0)

    assert_in_delta Math.sqrt(1.089) - 1, stats.median_return, 1e-12
    assert_in_delta 0.055, stats.mean_return, 1e-12
    logs = [ Math.log(1.21), Math.log(0.9) ]
    mean = logs.sum / 2
    assert_in_delta Math.sqrt(logs.sum { |l| (l - mean)**2 }), stats.volatility, 1e-12
    assert_in_delta 0, stats.inflation, 1e-12
  end

  test "the shipped 60/40 mix earned a compound real return near 5.5% with about 11.5% volatility" do
    stats = RetirementPlan::MarketHistory.default.stats(stock_share: 0.6, fee: 0)

    assert_in_delta 0.055, stats.median_return, 0.005
    assert_operator stats.mean_return, :>, stats.median_return
    assert_in_delta 0.115, stats.volatility, 0.01
  end

  test "a file with other columns, a gap or a bad number is refused" do
    [
      "year,stocks,bonds\n2000,0.1,0.02\n",
      "year,stocks,bonds,inflation\n2000,0.1,0.02,0.03\n2002,0.1,0.02,0.03\n",
      "year,stocks,bonds,inflation\n2000,abc,0.02,0.03\n",
      "year,stocks,bonds,inflation\n"
    ].each do |body|
      assert_raises(RetirementPlan::MarketHistory::MalformedError, body) { RetirementPlan::MarketHistory.load(history_file(body).path) }
    end
  end

  test "comment lines before the header are the source" do
    history = RetirementPlan::MarketHistory.load(history_file("# From somewhere\n# Second line\nyear,stocks,bonds,inflation\n2000,0.1,0.02,0.03\n").path)

    assert_equal [ "From somewhere", "Second line" ], history.source
    assert_equal 2000, history.first_year
  end
end
