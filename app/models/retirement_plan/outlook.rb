# The planner's chance-of-success projection: a plan run over many market
# paths, by one of three methods, with one of the withdrawal strategies in
# RetirementPlan::WithdrawalStrategy.
#
# Pure, like RetirementPlan::Simulation: every input is handed in, the seed
# and the market history among them; nothing here reads the clock, the
# database or the current request.
#
# Everything runs in real terms (today's money), on real returns, so a stream
# that rises with inflation is a constant amount. A fixed stream (a loan
# repayment) is nominal: each path deflates it by that path's own inflation,
# so it shrinks faster on a high-inflation path.
#
# Methods:
#   historical  every rolling start year in the history with a complete
#               window to the end of the plan (as FIRECalc and cFIREsim do).
#   bootstrap   historical Monte Carlo: paths of whole historical years drawn
#               in circular 5-year blocks, so each year keeps its stocks,
#               bonds and inflation together and runs of good or bad years
#               survive. Seeded per plan, so a plan always draws the same
#               paths.
#   parametric  Monte Carlo on a log-normal: each year's real growth is
#               exp(mu + sigma * z), z ~ N(0, 1), where e^mu - 1 is the
#               compound (median) real return and sigma the volatility of
#               log returns. Inflation is the plan's fixed rate.
#
# The plan's years run from the reference year to the year before the owner
# reaches the end age, so retiring at 65 with an end age of 95 is 30 retired
# years (end age less retirement age). The first year counts only the part
# left from the reference date, as in the Simulation.
#
# Within a year the withdrawal comes out first and the contribution goes in
# last, as in the Simulation. Before retirement the contribution is today's
# saving net of the user's own streams; from retirement, income beyond
# spending is reinvested.
#
# Success, per path:
#   constant strategy: every year's planned spending (and one-offs) is paid.
#   flexible strategies: every year at least the spending floor is paid. The
#     floor is the plan's (in today's money, counting income, never above
#     the year's planned spending), or without one 75% of the year's planned
#     spending.
class RetirementPlan::Outlook
  METHODS = %w[historical bootstrap parametric].freeze
  PATHS = 5_000
  # The FIRE search screens each candidate year on the first of the paths and
  # confirms a passing year on all of them.
  SEARCH_PATHS = 1_000
  BLOCK_YEARS = 5
  COHORT_YEARS = [ 1929, 1966, 2000 ].freeze
  DEFAULT_FLOOR_SHARE = 0.75
  PERCENTILES = [ 10, 50, 90 ].freeze
  # Half a cent of slack for the Float replay, as in RetirementPlan::MonteCarlo.
  SLACK = 0.005

  # Nearest-rank percentile, as RetirementPlan::MonteCarlo.
  def self.percentile(sorted, p)
    sorted[[ (p / 100.0 * sorted.size).ceil - 1, 0 ].max]
  end

  attr_reader :projection_method, :requested_method, :history, :birth_year, :end_age, :seed

  def initialize(as_of:, current_assets:, annual_contribution:, streams:, birth_year:, end_age:,
                 method:, withdrawal_strategy:, withdrawal_rate:, stock_share:, fee:, spending_floor:,
                 inflation_rate:, parametric_return:, parametric_volatility:, seed:,
                 history: RetirementPlan::MarketHistory.default, paths: PATHS)
    raise ArgumentError, "unknown method #{method.inspect}" unless METHODS.include?(method.to_s)

    @as_of = as_of.to_date
    @current_assets = current_assets.to_f
    @contribution = annual_contribution.to_f
    @streams = streams
    @birth_year = birth_year
    @end_age = end_age
    @history = history
    @seed = seed
    @path_count = paths
    @inflation_rate = inflation_rate.to_f
    @parametric_return = parametric_return.to_f
    @parametric_volatility = parametric_volatility.to_f
    @spending_floor = spending_floor&.to_f
    @strategy = RetirementPlan::WithdrawalStrategy.build(withdrawal_strategy, withdrawal_rate:, stock_share:)
    @growth_table = history.growth_factors(stock_share:, fee:)
    @inflation_table = history.inflation_factors
    raise ArgumentError, "the plan has no years: it ends before #{first_year}" if year_count < 1

    @requested_method = method.to_s
    # A plan longer than the history has no complete window to backtest.
    @projection_method = @requested_method == "historical" && window_count.zero? ? "bootstrap" : @requested_method
    build_flows
  end

  def first_year
    @as_of.year
  end

  # The year before the owner reaches the end age.
  def last_year
    birth_year + end_age - 1
  end

  def year_count
    last_year - first_year + 1
  end

  def flexible?
    @strategy.flexible?
  end

  def path_count
    paths.size
  end

  def window_count
    [ history.size - year_count + 1, 0 ].max
  end

  # End age less retirement age; from the reference year when already retired.
  def retired_years(retirement_year)
    last_year - [ retirement_year, first_year ].max + 1
  end

  # Whether any spending line is in force in a retired year. Without one the
  # money cannot run out, and a success rate would say 100% about nothing.
  def spending_in_retirement?(retirement_year)
    (split_for(retirement_year)...year_count).any? { |t| @expense_indexed[t] > 0 || @expense_fixed[t] > 0 }
  end

  # Share of the paths that succeed retiring in `retirement_year`.
  def success_rate(retirement_year)
    split = split_for(retirement_year)
    paths.count { |growth, inflation| replay(growth, inflation, split, stop_on_failure: true).first.nil? }.fdiv(path_count)
  end

  # Everything the planner shows about one retirement year. Balances are at
  # each year end, in today's money; `ages[i]` is the owner's age at the end
  # of year first_year + i.
  def result(retirement_year)
    split = split_for(retirement_year)
    failures = []
    columns = Array.new(year_count) { Array.new(path_count) }

    paths.each_with_index do |(growth, inflation), i|
      failed_at, shortfall, values = replay(growth, inflation, split, keep: true)
      values.each_with_index { |value, t| columns[t][i] = value }
      failures << [ failed_at, shortfall ] if failed_at
    end
    columns.each(&:sort!)
    ending = columns.last

    {
      retirement_year: retirement_year, retirement_age: retirement_year - birth_year,
      retired_years: retired_years(retirement_year), first_year: first_year,
      ages: (0...year_count).map { |t| age_at(t) },
      paths: path_count, success_rate: 1 - failures.size.fdiv(path_count),
      percentiles: PERCENTILES.to_h { |p| [ p, columns.map { |column| self.class.percentile(column, p).round(2) } ] },
      ending_balance: { 10 => self.class.percentile(ending, 10).round(2), 50 => self.class.percentile(ending, 50).round(2) },
      typical_depletion_age: failures.any? ? self.class.percentile(failures.map { |t, _| age_at(t) }.sort, 50) : nil,
      average_shortfall: failures.any? ? (failures.sum { |_, shortfall| shortfall } / failures.size).round(2) : nil
    }
  end

  # FIRE mode: the earliest retirement year whose success rate reaches
  # `target` (the confident year), and the earliest that reaches 50% (the
  # median-markets year). Either is nil when no year to the end of the plan
  # gets there. Every year is tried in turn: lasting is not monotonic in the
  # year, so a bisection could step over the answer.
  def search(target)
    target = target.to_f
    median_year = confident_year = nil

    (first_year..last_year).each do |year|
      next unless spending_in_retirement?(year)

      rate = screen(year, median_year ? target : [ 0.5, target ].min)
      next if rate.nil?

      median_year ||= year if rate >= 0.5
      if rate >= target && confirmed?(year, target)
        confident_year = year
        break
      end
    end

    { confident_year: confident_year, median_year: median_year }
  end

  # The plan run on history with its retirement starting in each of
  # COHORT_YEARS: the whole plan shifted so its retirement year falls on that
  # calendar year. A cohort whose shifted start falls before the history is
  # left out; one the history ends before finishing is `complete: false`,
  # reporting where it stood in the history's last year.
  def cohorts(retirement_year)
    split = split_for(retirement_year)
    COHORT_YEARS.filter_map { |year| cohort(year - history.first_year - split, split) }
  end

  # The complete historical window that does worst for this plan: the
  # earliest to run short, or with none short the lowest ending balance.
  def worst_cohort(retirement_year)
    split = split_for(retirement_year)
    return nil if window_count.zero?

    worst = (0...window_count).map { |s| [ s, replay(*window(s, year_count), split) ] }.min_by do |_s, (failed_at, _shortfall, _values, value)|
      [ failed_at ? 0 : 1, failed_at || 0, value ]
    end
    cohort(worst.first, split)
  end

  private
    def split_for(retirement_year)
      (retirement_year - first_year).clamp(0, year_count)
    end

    def age_at(t)
      first_year + t - birth_year
    end

    # As RetirementPlan::Simulation#first_year_fraction: 1 from 1 January,
    # 1/365 from 31 December.
    def first_year_fraction
      @first_year_fraction ||= ((@as_of.end_of_year - @as_of).to_i + 1).fdiv(@as_of.end_of_year.yday)
    end

    # Each year's flows, split by whether they rise with inflation (real, so
    # constant) or are fixed (nominal, deflated by each path's inflation).
    def build_flows
      n = year_count
      fraction = first_year_fraction
      @part = Array.new(n) { |t| t.zero? ? fraction : 1.0 }
      @pre_indexed, @pre_fixed, @income_indexed, @income_fixed,
        @expense_indexed, @expense_fixed, @one_off_indexed, @one_off_fixed = Array.new(8) { Array.new(n, 0.0) }

      n.times do |t|
        year = first_year + t
        @pre_indexed[t] = @contribution * @part[t]

        @streams.each do |stream|
          next unless stream.active_in?(year, first_year)

          amount = stream.annual_amount.to_f
          case stream.kind
          when "one_off"
            (stream.indexed ? @one_off_indexed : @one_off_fixed)[t] += amount
          when "income"
            (stream.indexed ? @income_indexed : @income_fixed)[t] += amount * @part[t]
            (stream.indexed ? @pre_indexed : @pre_fixed)[t] += amount * @part[t] unless stream.seeded
          when "expense"
            (stream.indexed ? @expense_indexed : @expense_fixed)[t] += amount * @part[t]
            (stream.indexed ? @pre_indexed : @pre_fixed)[t] -= amount * @part[t] unless stream.seeded
          end
        end
      end
    end

    # [growth factors, inflation factors] for every path, the first year's
    # each raised to the part of the year it covers.
    def paths
      @paths ||= case projection_method
      when "historical" then (0...window_count).map { |s| window(s, year_count) }
      when "bootstrap" then bootstrap_paths
      else parametric_paths
      end
    end

    def window(start, years)
      part_year(@growth_table[start, years], @inflation_table[start, years])
    end

    def bootstrap_paths
      rng = Random.new(@seed)
      size = history.size
      Array.new(@path_count) do
        indices = []
        while indices.size < year_count
          start = rng.rand(size)
          BLOCK_YEARS.times { |k| indices << (start + k) % size }
        end
        indices = indices.first(year_count)
        part_year(indices.map { |i| @growth_table[i] }, indices.map { |i| @inflation_table[i] })
      end
    end

    def parametric_paths
      rng = Random.new(@seed)
      mu = Math.log(1 + @parametric_return)
      sigma = @parametric_volatility
      fraction = first_year_fraction
      inflation = Array.new(year_count) { |t| t.zero? ? (1.0 + @inflation_rate)**fraction : 1.0 + @inflation_rate }.freeze
      normals = RetirementPlan::MonteCarlo.normals(rng, @path_count * year_count)

      normals.each_slice(year_count).map do |z|
        growth = z.each_with_index.map do |zt, t|
          t.zero? ? Math.exp(mu * fraction + sigma * Math.sqrt(fraction) * zt) : Math.exp(mu + sigma * zt)
        end
        [ growth, inflation ]
      end
    end

    def part_year(growth, inflation)
      fraction = first_year_fraction
      return [ growth, inflation ] if fraction == 1.0

      growth = growth.dup
      inflation = inflation.dup
      growth[0] **= fraction
      inflation[0] **= fraction
      [ growth, inflation ]
    end

    # One path: [the year index it first ran short (nil if never), the
    # spending it could not pay, its year-end values when kept, its final
    # value]. Short years keep running on what is left, so later income can
    # refill the portfolio.
    def replay(growth, inflation, split, keep: false, stop_on_failure: false)
      value = @current_assets
      deflator = 1.0
      failed_at = nil
      shortfall = 0.0
      values = keep ? Array.new(growth.size) : nil
      @strategy.start

      growth.size.times do |t|
        if t < split
          net = @pre_indexed[t] + @pre_fixed[t] / deflator
          contribution = net > 0 ? net : 0.0
          wanted = required = (net < 0 ? -net : 0.0)
        else
          expense = @expense_indexed[t] + @expense_fixed[t] / deflator
          income = @income_indexed[t] + @income_fixed[t] / deflator
          need = expense > income ? expense - income : 0.0
          contribution = income > expense ? income - expense : 0.0

          if @strategy.flexible?
            floor = @spending_floor ? [ @spending_floor * @part[t], expense ].min : expense * DEFAULT_FLOOR_SHARE
            required = floor > income ? floor - income : 0.0
            wanted = @strategy.amount(portfolio: value, need: need, part: @part[t], remaining: growth.size - t)
            wanted = required if wanted < required
          else
            wanted = required = need
          end
        end

        one_off = @one_off_indexed[t] + @one_off_fixed[t] / deflator
        wanted += one_off
        required += one_off

        if required > value + SLACK
          failed_at ||= t
          shortfall += required - [ value, 0.0 ].max
          return [ failed_at, shortfall, values, 0.0 ] if stop_on_failure

          paid = value
        else
          paid = wanted < value ? wanted : value
        end

        value = (value - paid) * growth[t] + contribution
        values[t] = value if keep
        deflator *= inflation[t]
      end

      [ failed_at, shortfall, values, value ]
    end

    # The success rate on the first SEARCH_PATHS paths, or nil as soon as
    # enough have failed that it cannot reach `threshold`.
    def screen(year, threshold)
      rate_over(paths.first(SEARCH_PATHS), year, threshold)
    end

    def confirmed?(year, target)
      return true if path_count <= SEARCH_PATHS

      !rate_over(paths, year, target).nil?
    end

    def rate_over(sample, year, threshold)
      split = split_for(year)
      allowed = (1 - threshold) * sample.size + 1e-9
      failures = 0

      sample.each do |growth, inflation|
        next if replay(growth, inflation, split, stop_on_failure: true).first.nil?

        failures += 1
        return nil if failures > allowed
      end
      1 - failures.fdiv(sample.size)
    end

    def cohort(start, split)
      return nil if start.negative? || start + split >= history.size

      years = [ year_count, history.size - start ].min
      failed_at, _shortfall, _values, value = replay(*window(start, years), split)
      {
        start_year: history.first_year + start + split,
        complete: years == year_count,
        depletion_age: failed_at && age_at(failed_at),
        end_balance: value.round(2),
        through_year: history.first_year + start + years - 1,
        through_age: age_at(years - 1)
      }
    end
end
