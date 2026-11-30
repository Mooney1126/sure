# How much a retired year takes from the portfolio, given the plan's spending
# for the year and the portfolio's value at its start. All amounts are in
# today's money.
#
# `need` is the year's planned spending less its income (never below zero);
# `part` the share of the year being planned (below 1 only in a part-year
# first year); `remaining` the plan years left, this one included.
#
# constant:   the plan's spending, every year, whatever markets do (the 4%
#             rule's inflation-adjusted withdrawal). Success: the money never
#             runs out.
# guardrails: Guyton-Klinger's capital-preservation and prosperity rules.
#             Spending starts at the plan; each later year, if it would be
#             more than 20% above the first year's withdrawal rate, it is cut
#             10% (not in the last 15 years), and if more than 20% below, it
#             is raised 10%. Cuts and raises carry forward.
# percent:    a fixed share of the portfolio each year (the plan's withdrawal
#             rate).
# vpw:        variable percentage withdrawal (the Bogleheads method): the
#             payment of an annuity due over the years left, at a real return
#             weighted from 5.0% for stocks and 1.9% for bonds, so the
#             portfolio is spent down by the end of the plan.
#
# The flexible strategies (all but constant) never pay less than the plan's
# spending floor while the money allows; see RetirementPlan::Outlook.
#
# Each strategy object carries one path's state: call #start before a path.
module RetirementPlan::WithdrawalStrategy
  NAMES = %w[constant guardrails percent vpw].freeze

  def self.build(name, withdrawal_rate:, stock_share:)
    case name.to_s
    when "constant" then Constant.new
    when "guardrails" then Guardrails.new
    when "percent" then Percent.new(withdrawal_rate)
    when "vpw" then Vpw.new(stock_share)
    else raise ArgumentError, "unknown withdrawal strategy #{name.inspect}"
    end
  end

  class Constant
    def flexible?
      false
    end

    def start; end

    def amount(portfolio:, need:, part:, remaining:)
      need
    end
  end

  class Guardrails
    BAND = 0.2
    ADJUSTMENT = 0.1
    # Guyton-Klinger leave out cuts this close to the end of the plan.
    NO_CUTS_IN_LAST_YEARS = 15

    attr_reader :multiplier

    def flexible?
      true
    end

    def start
      @multiplier = 1.0
      @initial_rate = nil
    end

    def amount(portfolio:, need:, part:, remaining:)
      return 0.0 if need <= 0 || portfolio <= 0

      full_year_need = need.to_f / part
      if @initial_rate.nil?
        @initial_rate = full_year_need / portfolio
      else
        rate = full_year_need * @multiplier / portfolio
        if rate > @initial_rate * (1 + BAND) && remaining > NO_CUTS_IN_LAST_YEARS
          @multiplier *= 1 - ADJUSTMENT
        elsif rate < @initial_rate * (1 - BAND)
          @multiplier *= 1 + ADJUSTMENT
        end
      end

      need * @multiplier
    end
  end

  class Percent
    def initialize(rate)
      @rate = rate.to_f
    end

    def flexible?
      true
    end

    def start; end

    def amount(portfolio:, need:, part:, remaining:)
      [ portfolio, 0.0 ].max * @rate * part
    end
  end

  class Vpw
    STOCK_RETURN = 0.05
    BOND_RETURN = 0.019

    def initialize(stock_share)
      share = stock_share.to_f
      @return = share * STOCK_RETURN + (1 - share) * BOND_RETURN
      @rates = {}
    end

    def flexible?
      true
    end

    def start; end

    # The withdrawal rate with `remaining` years to go: 100% in the last.
    def rate(remaining)
      @rates[remaining] ||= if remaining <= 1
        1.0
      elsif @return.zero?
        1.0 / remaining
      else
        @return / ((1 + @return) * (1 - (1 + @return)**-remaining))
      end
    end

    def amount(portfolio:, need:, part:, remaining:)
      [ portfolio, 0.0 ].max * rate(remaining) * part
    end
  end
end
