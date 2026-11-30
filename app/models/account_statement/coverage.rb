# frozen_string_literal: true

# Which statement periods of an account are covered, for its statement
# frequency. Monthly coverage expects every month up to the last completed one.
# Longer periods (quarters, half-years, years, calendar-aligned) are drawn as
# one block each: a block still running is not expected yet, one that ended
# within GRACE_PERIOD is due, and only after that is it missing.
class AccountStatement::Coverage
  FREQUENCIES = %w[monthly quarterly semiannual annual].freeze
  MONTHS_PER_PERIOD = { "monthly" => 1, "quarterly" => 3, "semiannual" => 6, "annual" => 12 }.freeze
  GRACE_PERIOD = 30.days
  # Statements sampled to infer an "auto" frequency, newest first.
  INFERENCE_SAMPLE = 6

  # `date` is the first day of the period, `end_date` its last.
  Month = Struct.new(:date, :end_date, :frequency, :status, :statements, :ambiguous_statements, keyword_init: true) do
    def expected?
      status != "not_expected"
    end

    def covered?
      status == "covered"
    end

    def missing?
      status == "missing"
    end

    def duplicate?
      status == "duplicate"
    end

    def ambiguous?
      status == "ambiguous"
    end

    def mismatched?
      status == "mismatched"
    end

    def not_expected?
      status == "not_expected"
    end

    def due?
      status == "due"
    end
  end
  Period = Month

  attr_reader :account, :start_month, :end_month, :expected_start_month, :expected_end_month, :selected_year, :available_years, :frequency, :today

  class << self
    def for_year(account, year)
      expected_end_month = default_expected_end_month
      expected_start_month = default_expected_start_month(account, fallback_end_month: expected_end_month)
      available_years = years_between(expected_start_month, expected_end_month)
      selected_year = resolve_year_value(year, available_years)

      new(
        account,
        start_month: Date.new(selected_year, 1, 1),
        end_month: Date.new(selected_year, 12, 1),
        expected_start_month: expected_start_month,
        expected_end_month: expected_end_month,
        selected_year: selected_year,
        available_years: available_years
      )
    end

    def years_for(account)
      expected_end_month = default_expected_end_month
      expected_start_month = default_expected_start_month(account, fallback_end_month: expected_end_month)

      years_between(expected_start_month, expected_end_month)
    end

    def resolve_year(account, year)
      resolve_year_value(year, years_for(account))
    end

    def default_expected_end_month
      Date.current.prev_month.beginning_of_month
    end

    # The account's statement frequency, with "auto" read from the length of
    # its latest statements: monthly until there are any.
    def frequency_for(account)
      frequency = account.statement_frequency.to_s
      return frequency if FREQUENCIES.include?(frequency)
      return "monthly" unless frequency == "auto"

      infer_frequency(account)
    end

    def infer_frequency(account)
      lengths = account.account_statements
        .where.not(period_start_on: nil).where.not(period_end_on: nil)
        .order(period_end_on: :desc)
        .limit(INFERENCE_SAMPLE)
        .pluck(:period_start_on, :period_end_on)
        .map { |start_on, end_on| (end_on - start_on).to_i + 1 }
      return "monthly" if lengths.empty?

      median = lengths.sort[lengths.size / 2]
      if median <= 45 then "monthly"
      elsif median <= 135 then "quarterly"
      elsif median <= 270 then "semiannual"
      else "annual"
      end
    end

    def default_expected_start_month(account, fallback_end_month: default_expected_end_month)
      candidates = [
        account.entries.minimum(:date),
        account.balances.minimum(:date),
        account.account_statements.where.not(period_start_on: nil).minimum(:period_start_on),
        account.family.account_statements.unmatched.where(suggested_account: account).where.not(period_start_on: nil).minimum(:period_start_on)
      ].compact

      start_month = (candidates.min || fallback_end_month.advance(months: -11)).to_date.beginning_of_month
      start_month > fallback_end_month ? fallback_end_month : start_month
    end

    private

      def years_between(start_month, end_month)
        (start_month.year..end_month.year).to_a.reverse
      end

      def resolve_year_value(year, available_years)
        requested_year = year.to_i if year.present?

        available_years.include?(requested_year) ? requested_year : available_years.first
      end
  end

  def initialize(account, start_month: nil, end_month: nil, expected_start_month: nil, expected_end_month: nil, selected_year: nil, available_years: nil, frequency: nil, today: Date.current)
    raise ArgumentError, "account is required" if account.nil?

    @account = account
    @today = today.to_date
    @frequency = FREQUENCIES.include?(frequency.to_s) ? frequency.to_s : self.class.frequency_for(account)
    @expected_end_month = (expected_end_month || end_month || self.class.default_expected_end_month).to_date.beginning_of_month
    resolved_expected_start_month = (expected_start_month || start_month || self.class.default_expected_start_month(account, fallback_end_month: @expected_end_month)).to_date.beginning_of_month
    @expected_start_month = resolved_expected_start_month > @expected_end_month ? @expected_end_month : resolved_expected_start_month
    @start_month = (start_month || @expected_start_month).to_date.beginning_of_month
    @end_month = (end_month || @expected_end_month).to_date.beginning_of_month
    @selected_year = selected_year
    @available_years = available_years || self.class.years_for(account)
  end

  def months
    @months ||= begin
      current = start_month
      result = []

      while current <= end_month
        result << build_month(current)
        current = current.next_month
      end

      result
    end
  end

  def monthly?
    frequency == "monthly"
  end

  # The blocks to draw: months, or the quarters, half-years or years that
  # overlap the range.
  def periods
    return months if monthly?

    @periods ||= begin
      step = MONTHS_PER_PERIOD.fetch(frequency)
      first = period_start_for(start_month)
      result = []
      current = first

      while current <= end_month
        result << build_period(current, current.advance(months: step - 1).end_of_month)
        current = current.advance(months: step)
      end

      result
    end
  end

  def summary_counts
    periods.group_by(&:status).transform_values(&:count)
  end

  private

    def period_start_for(date)
      step = MONTHS_PER_PERIOD.fetch(frequency)
      Date.new(date.year, ((date.month - 1) / step) * step + 1, 1)
    end

    def build_period(start_on, end_on)
      expected = start_on <= expected_end_month.end_of_month && end_on >= expected_start_month
      linked_statements = statements_covering_range(linked_statement_scope, start_on, end_on)
      ambiguous_statements = statements_covering_range(ambiguous_statement_scope, start_on, end_on)

      status = if !expected && linked_statements.empty?
        "not_expected"
      elsif linked_statements.many? && overlapping_statements?(linked_statements)
        "duplicate"
      elsif linked_statements.any? { |statement| statement.reconciliation_mismatched?(balance_lookup: balance_lookup) }
        "mismatched"
      elsif linked_statements.any?
        "covered"
      elsif end_on >= today
        "not_expected"
      elsif ambiguous_statements.any?
        "ambiguous"
      elsif today <= end_on + GRACE_PERIOD
        "due"
      else
        "missing"
      end

      Month.new(date: start_on, end_date: end_on, frequency: frequency, status: status, statements: linked_statements, ambiguous_statements: ambiguous_statements)
    end

    def statements_covering_range(statements, start_on, end_on)
      statements.select do |statement|
        statement.period_start_on.present? &&
          statement.period_end_on.present? &&
          statement.period_start_on <= end_on &&
          statement.period_end_on >= start_on
      end
    end

    def build_month(month)
      return Month.new(date: month, end_date: month.end_of_month, frequency: "monthly", status: "not_expected", statements: [], ambiguous_statements: []) unless expected_month?(month)

      linked_statements = statements_covering(linked_statement_scope, month)
      ambiguous_statements = statements_covering(ambiguous_statement_scope, month)

      status = if linked_statements.many? && overlapping_statements?(linked_statements)
        "duplicate"
      elsif linked_statements.any? { |statement| statement.reconciliation_mismatched?(balance_lookup: balance_lookup) }
        "mismatched"
      elsif linked_statements.any?
        "covered"
      elsif ambiguous_statements.any?
        "ambiguous"
      else
        "missing"
      end

      Month.new(date: month, end_date: month.end_of_month, frequency: "monthly", status: status, statements: linked_statements, ambiguous_statements: ambiguous_statements)
    end

    def expected_month?(month)
      month >= expected_start_month && month <= expected_end_month
    end

    def range_start
      monthly? ? start_month : period_start_for(start_month)
    end

    def range_end
      monthly? ? end_month.end_of_month : period_start_for(end_month).advance(months: MONTHS_PER_PERIOD.fetch(frequency) - 1).end_of_month
    end

    def linked_statement_scope
      @linked_statement_scope ||= account.account_statements
        .where("period_start_on <= ? AND period_end_on >= ?", range_end, range_start)
        .ordered
        .to_a
    end

    def ambiguous_statement_scope
      @ambiguous_statement_scope ||= account.family.account_statements
        .unmatched
        .where(suggested_account: account)
        .where("period_start_on <= ? AND period_end_on >= ?", range_end, range_start)
        .ordered
        .to_a
    end

    def statements_covering(statements, month)
      month_start = month.to_date.beginning_of_month
      month_end = month_start.end_of_month

      statements.select do |statement|
        statement.period_start_on.present? &&
          statement.period_end_on.present? &&
          statement.period_start_on <= month_end &&
          statement.period_end_on >= month_start
      end
    end

    def overlapping_statements?(statements)
      statements.combination(2).any? do |a, b|
        a.period_start_on <= b.period_end_on &&
          b.period_start_on <= a.period_end_on
      end
    end

    def balance_lookup
      @balance_lookup ||= begin
        currencies = linked_statement_scope.map(&:statement_currency).compact.uniq
        dates = linked_statement_scope.flat_map { |statement| [ statement.period_start_on, statement.period_end_on ] }.compact.uniq
        balances = if currencies.any? && dates.any?
          account.balances.where(currency: currencies, date: dates).to_a
        else
          []
        end
        by_key = balances.index_by { |balance| [ balance.date, balance.currency ] }

        ->(date, currency) { by_key[[ date, currency ]] }
      end
    end
end
