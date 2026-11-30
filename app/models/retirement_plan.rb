# A user's retirement plan: the settings behind the FIRE figures.
#
# Per user, not per family: the figures a plan drives are built from the
# accounts its user can see (see #projection), so a family-level plan would
# project a different set of accounts for each member who opened it.
class RetirementPlan < ApplicationRecord
  belongs_to :user
  has_many :streams, class_name: "RetirementPlan::Stream", dependent: :destroy
  has_many :funding_links, class_name: "RetirementPlan::FundingAccount", dependent: :destroy

  validates :safe_withdrawal_rate, presence: true,
                                   numericality: { greater_than: 0, less_than_or_equal_to: 1 }
  validates :expected_annual_return, presence: true,
                                     numericality: { greater_than: -1, less_than_or_equal_to: 1 }
  # Blank means "derive it from income and expenses", which is a different
  # answer from an explicit zero.
  validates :savings_rate, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 1 },
                           allow_nil: true
  validate :percent_inputs_are_numbers

  # The year-by-year planner. Mirrors the database checks.
  MODES = %w[traditional fire].freeze
  validates :end_age, numericality: { only_integer: true, greater_than_or_equal_to: 50, less_than_or_equal_to: 120 }
  validates :birth_year, numericality: { only_integer: true, greater_than_or_equal_to: 1900, less_than_or_equal_to: 2100 },
                         allow_nil: true
  validates :inflation_rate, presence: true, numericality: { greater_than: -1, less_than_or_equal_to: 1 }
  validates :mode, inclusion: { in: MODES }

  # Monte Carlo. Mirrors the database checks.
  validates :return_volatility, presence: true, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 1 }
  validates :success_target, presence: true, numericality: { greater_than: 0, less_than_or_equal_to: 1 }

  # The chance-of-success projection (RetirementPlan::Outlook). Mirrors the
  # database checks.
  PROJECTION_METHODS = RetirementPlan::Outlook::METHODS
  WITHDRAWAL_STRATEGIES = RetirementPlan::WithdrawalStrategy::NAMES
  MAX_ANNUAL_FEE = BigDecimal("0.05")
  validates :projection_method, inclusion: { in: PROJECTION_METHODS }
  validates :withdrawal_strategy, inclusion: { in: WITHDRAWAL_STRATEGIES }
  validates :stock_share, presence: true, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 1 }
  validates :annual_fee, presence: true, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: MAX_ANNUAL_FEE }
  validates :spending_floor, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :custom_returns, inclusion: { in: [ true, false ] }

  # A client or form that changes the expected return or volatility means the
  # plan to use them, unless it says otherwise in the same change.
  before_validation :use_custom_returns, if: -> { (will_save_change_to_expected_annual_return? || will_save_change_to_return_volatility?) && !will_save_change_to_custom_returns? }

  # The user's saved plan, or an unsaved one carrying the column defaults.
  # Never writes: opening a page must not create a row.
  def self.for(user)
    find_by(user: user) || new(user: user)
  end

  PERCENT_ATTRIBUTES = %i[safe_withdrawal_rate expected_annual_return savings_rate inflation_rate return_volatility success_target
                          stock_share annual_fee].freeze

  # The form speaks in percent; the columns hold fractions. Blank stays blank,
  # which for the savings rate means "derive it". Input that is not a number
  # is refused, not read as zero: "abc".to_d is 0, and an explicit 0% savings
  # rate switches off the derived one. The attribute keeps what it held, and
  # the error sits on the field the user typed into.
  PERCENT_ATTRIBUTES.each do |attribute|
    define_method(:"#{attribute}_percent") do
      value = public_send(attribute)
      value && (value * 100)
    end

    define_method(:"#{attribute}_percent=") do |percent|
      non_numeric_percents.delete(attribute)

      if percent.blank?
        public_send(:"#{attribute}=", nil)
      elsif (parsed = BigDecimal(percent.to_s.strip, exception: false))
        public_send(:"#{attribute}=", parsed / 100)
      else
        non_numeric_percents << attribute
      end
    end
  end

  # The account types whose balance is money the user could live off:
  # cash, and what is invested. A property or a vehicle is wealth, but not a
  # portfolio a withdrawal rate can be applied to.
  LIQUID_AND_INVESTMENT_TYPES = %w[Depository Investment Crypto].freeze

  # Money moved into an investment account is spending in IncomeStatement
  # while the family counts it so (investment_contributions_as_spending, on by
  # default), which can be right for a budget. For a FIRE plan it is always
  # saving: counted as spending, it would raise the FI number and lower the
  # derived savings rate at once. So the plan leaves it out whatever the
  # family's setting. Loan payments stay in the spending behind the savings
  # rate, because until a loan is paid off they are money the user has to
  # find every month.
  SAVING_KINDS = %w[investment_contribution].freeze

  # Living costs, which the FI number is built from, leave out loan payments
  # as well as contributions: a loan payment stops when the loan is paid off,
  # so it is not spending a retired portfolio has to fund every year. The
  # planner seeds its living-costs stream from the same figure, and each loan
  # gets its own stream, so counting its payment here too would count it twice.
  LIVING_COSTS_EXCLUDED_KINDS = %w[investment_contribution loan_payment].freeze

  # `as_of` dates the balances and the window the medians are taken over: the
  # 12 complete months before `as_of`'s month, for living costs and for the
  # spending and income behind the savings rate alike. A median over the whole
  # history let years of near-empty months from before an account was linked
  # (a few dollars of interest each) pull the income far below what the
  # household earns now.
  #
  # The assets come first: converting them can fetch and store a missing rate,
  # and the medians read stored rates only. Every account is converted, linked
  # or not, since the medians take in every account's spending.
  def projection(as_of:)
    assets_as_of(as_of)
    current_assets = funding_total(as_of)

    edited = edited_living_costs(as_of)

    RetirementPlan::Projection.new(
      annual_living_costs: edited || annual_living_costs(as_of),
      living_costs_source: edited ? :stream : :spending,
      annual_expenses: annual_expenses(as_of: as_of),
      annual_income: annual_income(as_of: as_of),
      current_assets: current_assets,
      safe_withdrawal_rate: safe_withdrawal_rate,
      savings_rate: savings_rate
    )
  end

  # Only the savings side of #projection: tracked income, spending and the
  # saved rate, without the balances and living costs #projection converts
  # and queries. Its FI number and progress are left empty.
  def savings_projection
    RetirementPlan::Projection.new(annual_living_costs: 0, annual_expenses: annual_expenses, annual_income: annual_income,
                                   current_assets: 0, safe_withdrawal_rate: safe_withdrawal_rate, savings_rate: savings_rate)
  end

  def annual_income(as_of: Date.current)
    income_statement.median_income(interval: "month", period: recent_period(as_of)).to_d * 12
  end

  def annual_expenses(as_of: Date.current)
    income_statement.median_expense(interval: "month", excluding_kinds: SAVING_KINDS, period: recent_period(as_of)).to_d * 12
  end

  # --- The year-by-year planner ---------------------------------------------

  # The year-by-year projection for a traditional plan, retiring in the year of
  # the plan's date (or `retirement_year`, when given). Nil until the plan has
  # a birth year and a retirement date: without them there is no end age and
  # no retirement to plan to. Nil too when retirement falls after the end age,
  # since there is then no retirement inside the plan to fund.
  def simulation(as_of:, retirement_year: retirement_date&.year)
    return nil if retirement_year.nil? || !plannable?(as_of)
    return nil if retirement_year > birth_year + end_age

    RetirementPlan::Simulation.new(**simulation_inputs(as_of:), retirement_year: retirement_year)
  end

  # The milestones on the path the planner draws: a quarter, a half, three
  # quarters and all of #projection's FI number, and Coast FI measured to the
  # plan's retirement date. The page hands in the simulation it draws, so in
  # FIRE mode they follow the path to the solved retirement year.
  #
  # Coast FI needs the plan's saved retirement date. A FIRE plan that leaves
  # the date blank and relies on the solver gets the four FI milestones and
  # no Coast FI; the page should say why rather than show nothing.
  def milestones(as_of:, simulation: self.simulation(as_of: as_of))
    return [] if simulation.nil? || !plannable?(as_of)

    RetirementPlan::Milestones.new(
      rows: simulation.rows, current_assets: simulation.current_assets,
      fi_number: projection(as_of: as_of).fi_number,
      expected_annual_return: effective_expected_return, inflation_rate: inflation_rate,
      retirement_year: retirement_date&.year, path_retirement_year: simulation.retirement_year,
      first_year: as_of.year, first_year_fraction: simulation.first_year_fraction, birth_year: birth_year
    ).all
  end

  # FIRE mode: the earliest year the money lasts to the end age.
  def solve(as_of:)
    return nil unless plannable?(as_of)

    RetirementPlan::Solver.new(**simulation_inputs(as_of:)).call
  end

  # --- Monte Carlo -----------------------------------------------------------

  MONTE_CARLO_PATHS = 5_000

  # Fixed by the plan, so a plan always draws the same paths: the same inputs
  # give the same answer on every visit.
  def monte_carlo_seed
    Zlib.crc32(id.to_s)
  end

  # The run for this plan: retiring on its date, or in FIRE mode in the
  # expected-returns year. Nil while the plan cannot be simulated, on the
  # same terms as #simulation: unsaved (the seed is the plan's id), no years
  # to plan, no retirement date, or retirement after the end age.
  def monte_carlo(as_of:)
    return nil if new_record? || !plannable?(as_of)

    year = monte_carlo_retirement_year(as_of)
    return nil if year.nil? || year > birth_year + end_age

    projection = projection(as_of: as_of)
    RetirementPlan::MonteCarlo.new(
      simulation_inputs: simulation_inputs(as_of:), retirement_year: year,
      annual_income: projection.annual_income, savings_rate: projection.effective_savings_rate,
      volatility: effective_return_volatility, seed: monte_carlo_seed, paths: MONTE_CARLO_PATHS
    )
  end

  # --- Market assumptions and the chance-of-success projection ---------------

  # What the plan's mix of stocks and bonds earned in real terms over the
  # market history, after its fee.
  def market_assumptions
    RetirementPlan::MarketHistory.default.stats(stock_share: stock_share, fee: annual_fee)
  end

  # The compound yearly return before inflation that the year-by-year
  # planner and the API's legacy Monte Carlo grow at: the plan's own figure
  # when it keeps custom returns, otherwise the mix's historical compound
  # real return carried over the plan's inflation.
  def effective_expected_return
    return expected_annual_return if custom_returns

    ((1 + market_assumptions.median_return.to_d) * (1 + inflation_rate.to_d) - 1).round(4)
  end

  def effective_return_volatility
    return return_volatility if custom_returns

    market_assumptions.volatility.to_d.round(4)
  end

  # The compound real return and volatility of the parametric method.
  def parametric_return
    return market_assumptions.median_return unless custom_returns

    ((1 + expected_annual_return.to_d) / (1 + inflation_rate.to_d) - 1).to_f
  end

  def parametric_volatility
    custom_returns ? return_volatility.to_f : market_assumptions.volatility
  end

  # The chance-of-success run for this plan. Nil on the same terms as
  # #monte_carlo, and when the plan has no year before its end age.
  def outlook(as_of:)
    return nil if new_record? || !plannable?(as_of)
    return nil if birth_year + end_age - 1 < as_of.year

    inputs = simulation_inputs(as_of:)
    RetirementPlan::Outlook.new(
      as_of: as_of, current_assets: inputs[:current_assets], annual_contribution: inputs[:annual_contribution],
      streams: inputs[:streams], birth_year: birth_year, end_age: end_age,
      method: projection_method, withdrawal_strategy: withdrawal_strategy, withdrawal_rate: safe_withdrawal_rate,
      stock_share: stock_share, fee: annual_fee, spending_floor: spending_floor, inflation_rate: inflation_rate,
      parametric_return: parametric_return, parametric_volatility: parametric_volatility,
      seed: monte_carlo_seed
    )
  end

  # The projection's answers as plain values, so a caller can cache them.
  # Nil while the plan cannot be run (see #outlook) or has no retirement year
  # inside it. `status` is :no_retirement_spending, with no figures, when no
  # spending line is in force once retired: the money could not run out.
  #
  # In FIRE mode the run is for the confident year (the earliest whose
  # success rate reaches the target), else the median-markets year, else the
  # last year of the plan.
  def outlook_result(as_of:)
    run = outlook(as_of: as_of)
    return nil if run.nil?

    search = run.search(success_target) if mode == "fire"
    year = mode == "fire" ? (search[:confident_year] || search[:median_year] || run.last_year) : retirement_date&.year
    return nil if year.nil? || year > run.last_year

    base = {
      as_of: as_of, method: run.projection_method, requested_method: run.requested_method,
      withdrawal_strategy: withdrawal_strategy, flexible: run.flexible?,
      success_definition: run.flexible? ? :spending_floor : :never_runs_out,
      confident_year: search&.dig(:confident_year), median_year: search&.dig(:median_year),
      data_first_year: run.history.first_year, data_last_year: run.history.last_year
    }
    return base.merge(status: :no_retirement_spending, retirement_year: year) unless run.spending_in_retirement?(year)

    base.merge(status: :ok, **run.result(year), cohorts: run.cohorts(year), worst_cohort: run.worst_cohort(year))
  end

  # The accounts a user may fund the plan from: the ones the default funding
  # set draws on. Anything else, a property say, has no balance the funding
  # total counts, so linking it would leave the plan with nothing.
  def eligible_funding_accounts
    finance_accounts.where(accountable_type: LIQUID_AND_INVESTMENT_TYPES)
  end

  # Seeds the plan's streams from the user's spending and loans, once. Called
  # by the controller after a save, never on a page view, with the page's
  # reference date. The row lock reloads the plan, so two saves that race
  # here seed once between them. The plan is marked seeded every time, so a
  # seeded stream the user deletes does not come back.
  def seed_streams!(as_of:)
    # with_lock reloads the row; a new record has none, and would either fail
    # on streams.create! or be saved here as a side effect.
    raise ArgumentError, "seed_streams! needs a saved plan" if new_record?

    with_lock do
      next if streams_seeded_on.present?

      seed_living_costs(as_of)
      seed_loans(as_of)
      update!(streams_seeded_on: as_of)
    end
  end

  # Accounts left out of the asset total for want of an exchange rate on the
  # reference date. The card says so rather than showing a quietly low figure.
  def unconverted_account_count(as_of:)
    funding_assets(as_of).unconverted_count
  end

  # Streams left out of the simulation for want of an exchange rate into the
  # family's currency. An expense left out makes the plan look better than it
  # is, so the page should warn when this is above zero.
  def unconverted_stream_count(as_of:)
    streams_as_of(as_of).unconverted_count
  end

  # The streams the simulation reads: each converted into the family's
  # currency at `as_of`'s rate, those with no rate left out.
  def converted_streams(as_of:)
    streams_as_of(as_of).streams
  end

  private
    def use_custom_returns
      self.custom_returns = true
    end

    def non_numeric_percents
      @non_numeric_percents ||= Set.new
    end

    def percent_inputs_are_numbers
      non_numeric_percents.each { |attribute| errors.add(:"#{attribute}_percent", :not_a_number) }
    end

    AssetTotal = Data.define(:total, :unconverted_count)
    SimulationStreams = Data.define(:streams, :unconverted_count)

    # A plan runs from the reference year to the end-age year. With the owner
    # born after the reference year, or the end age already past, there are
    # no years to plan: an empty table would read as a plan that lasts.
    def plannable?(as_of)
      birth_year.present? && birth_year <= as_of.year && birth_year + end_age >= as_of.year
    end

    # Called only for a plannable plan, so `solve` always answers.
    def monte_carlo_retirement_year(as_of)
      return retirement_date&.year unless mode == "fire"

      solve(as_of: as_of).retirement_year || (birth_year + end_age)
    end

    # Two spending figures, on purpose. The contribution before retirement is
    # #projection's: income less the median month of the last 12, without
    # contributions, loan payments in. Spending after it is the streams. The
    # living-costs stream is seeded once from #annual_living_costs; once the
    # user changes its amount, the FI number follows the line instead
    # (#edited_living_costs).
    def simulation_inputs(as_of:)
      {
        as_of: as_of,
        current_assets: funding_total(as_of),
        annual_contribution: projection(as_of: as_of).annual_contribution,
        expected_annual_return: effective_expected_return,
        inflation_rate: inflation_rate,
        streams: RetirementPlan::Simulation.value_streams_on(streams_as_of(as_of).streams, as_of: as_of, inflation_rate: inflation_rate),
        birth_year: birth_year,
        end_age: end_age
      }
    end

    # Each stream in the family's currency. A stream with no rate into it is
    # left out and counted (see #unconverted_stream_count), as an account with
    # none is left out of the asset total.
    def streams_as_of(as_of)
      @streams_as_of ||= {}
      @streams_as_of[as_of] ||= begin
        unconverted = 0
        converted = streams.filter_map do |stream|
          stream.to_simulation_stream(currency: user.family.currency, date: as_of)
        rescue Money::ConversionError
          unconverted += 1
          nil
        end
        SimulationStreams.new(streams: converted, unconverted_count: unconverted)
      end
    end

    # Linked accounts when any the user picked can still fund the plan,
    # otherwise the default set. A deleted account takes its link with it; one
    # hidden, excluded from reports or no longer shared keeps its link but
    # leaves the eligible set, and falls back the same way rather than
    # funding the plan with nothing.
    #
    # Progress, the simulation and the milestones all measure this one total.
    def funding_total(as_of)
      funding_assets(as_of).total
    end

    def funding_assets(as_of)
      @funding_assets ||= {}
      @funding_assets[as_of] ||= begin
        linked = eligible_funding_accounts.where(id: funding_links.select(:account_id))
        linked.exists? ? asset_total(as_of, linked) : assets_as_of(as_of)
      end
    end

    # The living-costs line's amount in today's money, when the FI number
    # should be built from it: the user has changed its amount, it is still an
    # expense, and it is in force in the first year of retirement (the saved
    # retirement date's year; with none, the reference year in FIRE mode, and
    # nothing for a traditional plan). A line that ends part-way through
    # retirement counts in full: cautious, never optimistic. Nil otherwise,
    # and when the line has no rate into the family's currency.
    def edited_living_costs(as_of)
      line = streams.find { |stream| stream.source == "seeded_living_costs" }
      return nil unless line&.kind == "expense" && line.amount_edited?

      first_year = retirement_date&.year || (as_of.year if mode == "fire")
      return nil if first_year.nil?
      return nil if line.start_year && line.start_year > first_year
      return nil if line.end_year && line.end_year < first_year

      amount = line.to_simulation_stream(currency: user.family.currency, date: as_of).annual_amount
      line.indexed? ? amount * RetirementPlan::Simulation.inflation_between(line.valued_on, as_of, inflation_rate.to_d) : amount
    rescue Money::ConversionError
      nil
    end

    def seed_living_costs(as_of)
      annual = annual_living_costs(as_of)
      return unless annual.positive?

      streams.create!(kind: "expense", source: "seeded_living_costs", indexed: true, valued_on: as_of,
                      name: I18n.t("retirement_plans.streams.seeded.living_costs"), annual_amount: annual)
    end

    # Each loan's repayment, at the payment in force on the reference date,
    # until the year its projection pays it off. A loan its repayment no
    # longer clears has no payoff date, but the contract still asks for that
    # repayment until maturity, so its stream ends there. A loan whose
    # projection does not apply (nothing left to pay, or no payments left)
    # seeds nothing rather than an invented figure. The repayment is kept in
    # the loan's own currency and converted when the plan is simulated, as
    # any stream is, so a loan with no rate yet is seeded all the same and
    # counted by #unconverted_stream_count until the rate arrives.
    def seed_loans(as_of)
      finance_accounts.where(accountable_type: "Loan").includes(:accountable).find_each do |account|
        projection = Loan::PayoffProjection.new(account.accountable, as_of: as_of)
        next unless projection.applicable?

        schedule = account.accountable.amortization_schedule
        payment = schedule&.payment_in_force(as_of)
        next if payment.nil?

        end_date = projection.payoff_date || schedule.payoff_date
        # Twelve: AmortizationSchedule#payment_schedule is monthly.
        streams.create!(kind: "expense", source: "seeded_loan", indexed: false, valued_on: as_of, account: account, name: account.name,
                        annual_amount: payment.amount * 12, currency: payment.currency.iso_code, end_year: end_date.year)
      end
    end

    # The 12 whole months before the reference date's month. The median is
    # taken over the months in it with spending: a month with none is left
    # out, not counted as zero.
    # The 12 complete months before `as_of`'s month.
    def recent_period(as_of)
      month_start = as_of.beginning_of_month
      Period.custom(start_date: month_start - 12.months, end_date: month_start - 1.day)
    end
    alias_method :living_costs_period, :recent_period

    def annual_living_costs(as_of)
      income_statement.median_expense(
        interval: "month", excluding_kinds: LIVING_COSTS_EXCLUDED_KINDS, period: living_costs_period(as_of)
      ).to_d * 12
    end

    # The same scope InvestmentStatement#investment_accounts uses:
    # what this user counts in their own finances. Family-wide would show a
    # member the combined balance of accounts never shared with them.
    def finance_accounts
      user.family.accounts.visible.included_in_reports.included_in_finances_for(user)
    end

    # Account scope passed explicitly, as Goal#median_monthly_expense does, so
    # the figures are this plan's user's whoever happens to be Current.
    def income_statement
      @income_statement ||= IncomeStatement.new(user.family, user: user, accounts: finance_accounts)
    end

    def assets_as_of(as_of)
      @assets_as_of ||= {}
      @assets_as_of[as_of] ||= asset_total(as_of, finance_accounts)
    end

    # `exchange_to` goes through ExchangeRate.find_or_fetch_rate, the repo-wide
    # path: with no rate stored within five days of the date it asks the
    # provider and stores the answer, so a page view can make one call and one
    # write per foreign-currency account. ConversionError is rescued only after
    # that.
    def asset_total(as_of, accounts)
      currency = user.family.currency
      total = BigDecimal("0")
      unconverted = 0

      latest_balances(as_of, accounts).each do |row|
        total += Money.new(row.balance, row.currency).exchange_to(currency, date: as_of).amount
      rescue Money::ConversionError
        unconverted += 1
      end

      AssetTotal.new(total: total, unconverted_count: unconverted)
    end

    # Each account's latest balance on or before the reference date, in the
    # account's own currency.
    def latest_balances(as_of, accounts)
      # By id rather than `merge`: the finance scope is DISTINCT, which cannot
      # sit in front of DISTINCT ON.
      Balance
        .joins(:account)
        .where(account_id: accounts.where(accountable_type: LIQUID_AND_INVESTMENT_TYPES).select(:id))
        .where("balances.date <= ?", as_of)
        .where("balances.currency = accounts.currency")
        .select("DISTINCT ON (balances.account_id) balances.account_id, balances.balance, balances.currency")
        .order("balances.account_id, balances.date DESC")
    end
end
