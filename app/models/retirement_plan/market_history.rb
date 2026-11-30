# US market history the planner's projection methods draw on: each year's
# real (after-inflation) total return of stocks and of 10-year Treasuries,
# and that year's CPI inflation, from db/data/market_history.csv (derived from
# Robert J. Shiller's public dataset; the file's header keeps the source).
#
# Returns are real, so a path built from them is in today's money and a
# spending line that rises with inflation is a constant amount on it.
class RetirementPlan::MarketHistory
  PATH = Rails.root.join("db/data/market_history.csv")
  COLUMNS = %w[year stocks bonds inflation].freeze

  Year = Data.define(:year, :stocks, :bonds, :inflation)

  # What a mix of stocks and bonds earned over the history, after the fee:
  # `median_return` is the compound (geometric) yearly real return, the one
  # a typical path grows at; `mean_return` the arithmetic average of the
  # years, which is higher; `volatility` the standard deviation of the yearly
  # log returns; `inflation` the compound yearly CPI inflation.
  Stats = Data.define(:median_return, :mean_return, :volatility, :inflation)

  class MalformedError < StandardError; end

  class << self
    def default
      @default ||= load(PATH)
    end

    def load(path)
      lines = File.readlines(path, chomp: true)
      source = lines.take_while { |line| line.start_with?("#") }.map { |line| line.delete_prefix("#").strip }
      rows = CSV.parse(lines.drop(source.size).join("\n"), headers: true)
      raise MalformedError, "expected columns #{COLUMNS.join(', ')}" unless rows.headers == COLUMNS

      years = rows.map do |row|
        Year.new(year: Integer(row["year"]), stocks: Float(row["stocks"]), bonds: Float(row["bonds"]), inflation: Float(row["inflation"]))
      end
      new(years, source: source)
    rescue ArgumentError, TypeError => e
      raise MalformedError, e.message
    end
  end

  attr_reader :years, :source, :digest

  def initialize(years, source: [])
    raise MalformedError, "no years" if years.empty?
    raise MalformedError, "years must be consecutive" unless years.each_cons(2).all? { |a, b| b.year == a.year + 1 }

    @years = years.freeze
    @source = source.freeze
    @digest = Digest::SHA256.hexdigest(years.map { |y| [ y.year, y.stocks, y.bonds, y.inflation ] }.to_json)
  end

  def first_year
    years.first.year
  end

  def last_year
    years.last.year
  end

  def size
    years.size
  end

  # Each year's real growth factor for a portfolio rebalanced every year to
  # `stock_share` in stocks and the rest in bonds, after a yearly `fee`
  # taken from the balance.
  def growth_factors(stock_share:, fee:)
    @growth_factors ||= {}
    @growth_factors[[ stock_share.to_f, fee.to_f ]] ||= begin
      share = stock_share.to_f
      keep = 1.0 - fee.to_f
      years.map { |y| (1.0 + share * y.stocks + (1.0 - share) * y.bonds) * keep }.freeze
    end
  end

  # Each year's 1 + inflation.
  def inflation_factors
    @inflation_factors ||= years.map { |y| 1.0 + y.inflation }.freeze
  end

  def stats(stock_share:, fee:)
    factors = growth_factors(stock_share:, fee:)
    logs = factors.map { |factor| Math.log(factor) }
    mean_log = logs.sum / logs.size
    variance = logs.sum { |log| (log - mean_log)**2 } / (logs.size - 1)

    Stats.new(
      median_return: Math.exp(mean_log) - 1,
      mean_return: factors.sum / factors.size - 1,
      volatility: Math.sqrt(variance),
      inflation: Math.exp(inflation_factors.sum { |factor| Math.log(factor) } / size) - 1
    )
  end
end
