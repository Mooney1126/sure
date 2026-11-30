# frozen_string_literal: true

require "test_helper"

class AccountStatement::CoverageTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @account = Account.create!(
      family: @family, owner: users(:family_admin), name: "401(k)", balance: 0, currency: "USD",
      accountable: Investment.new
    )
  end

  test "monthly coverage is unchanged: last month is missing at once, no due status" do
    today = Date.new(2026, 11, 30)
    coverage = AccountStatement::Coverage.new(@account, start_month: Date.new(2026, 9, 1), end_month: Date.new(2026, 10, 1), today: today)

    assert coverage.monthly?
    assert_equal coverage.months, coverage.periods
    assert_equal %w[missing missing], coverage.periods.map(&:status)
  end

  test "quarterly coverage: covered, missing after the grace window, due within it, not expected while running" do
    @account.update!(statement_frequency: "quarterly")
    statement(Date.new(2026, 1, 1), Date.new(2026, 3, 31))

    statuses = statuses_on(Date.new(2026, 10, 20), year: 2026)

    assert_equal "covered", statuses[Date.new(2026, 1, 1)]
    assert_equal "missing", statuses[Date.new(2026, 4, 1)]
    assert_equal "due", statuses[Date.new(2026, 7, 1)], "Q3 ended 20 days ago"
    assert_equal "not_expected", statuses[Date.new(2026, 10, 1)], "Q4 is still running"
  end

  test "the grace window ends 30 days after the period" do
    @account.update!(statement_frequency: "quarterly")

    assert_equal "due", statuses_on(Date.new(2026, 10, 30), year: 2026)[Date.new(2026, 7, 1)]
    assert_equal "missing", statuses_on(Date.new(2026, 10, 31), year: 2026)[Date.new(2026, 7, 1)]
  end

  test "quarters are drawn as one block each" do
    @account.update!(statement_frequency: "quarterly")
    coverage = coverage_on(Date.new(2027, 2, 15), year: 2026)

    assert_equal 4, coverage.periods.size
    assert_equal [ Date.new(2026, 4, 1), Date.new(2026, 6, 30) ], [ coverage.periods.second.date, coverage.periods.second.end_date ]
    assert(coverage.periods.all? { |period| period.frequency == "quarterly" })
  end

  test "half-years and years" do
    @account.update!(statement_frequency: "semiannual")
    statement(Date.new(2025, 1, 1), Date.new(2025, 6, 30))
    statuses = statuses_on(Date.new(2026, 3, 1), year: 2025)
    assert_equal({ Date.new(2025, 1, 1) => "covered", Date.new(2025, 7, 1) => "missing" }, statuses)

    @account.update!(statement_frequency: "annual")
    statuses = statuses_on(Date.new(2026, 1, 20), year: 2025)
    assert_equal({ Date.new(2025, 1, 1) => "covered" }, statuses)
  end

  test "periods before the account's history are not expected" do
    @account.update!(statement_frequency: "quarterly")
    @account.entries.create!(date: Date.new(2026, 5, 10), name: "Opening", amount: 0, currency: "USD", entryable: Valuation.new(kind: "opening_anchor"))

    statuses = statuses_on(Date.new(2027, 3, 1), year: 2026)

    assert_equal "not_expected", statuses[Date.new(2026, 1, 1)]
    assert_equal "missing", statuses[Date.new(2026, 4, 1)]
  end

  test "auto reads the frequency from the statements' length" do
    @account.update!(statement_frequency: "auto")
    assert_equal "monthly", AccountStatement::Coverage.frequency_for(@account)

    statement(Date.new(2026, 1, 1), Date.new(2026, 3, 31))
    statement(Date.new(2026, 4, 1), Date.new(2026, 6, 30))
    assert_equal "quarterly", AccountStatement::Coverage.frequency_for(@account)

    statement(Date.new(2025, 1, 1), Date.new(2025, 12, 31))
    statement(Date.new(2024, 1, 1), Date.new(2024, 12, 31))
    statement(Date.new(2023, 1, 1), Date.new(2023, 12, 31))
    assert_equal "annual", AccountStatement::Coverage.frequency_for(@account)
  end

  private
    def coverage_on(today, year:)
      travel_to(today) { AccountStatement::Coverage.for_year(@account, year) }.then do |coverage|
        AccountStatement::Coverage.new(
          @account,
          start_month: coverage.start_month, end_month: coverage.end_month,
          expected_start_month: coverage.expected_start_month, expected_end_month: coverage.expected_end_month,
          selected_year: year, available_years: coverage.available_years, today: today
        )
      end
    end

    def statuses_on(today, year:)
      coverage_on(today, year: year).periods.to_h { |period| [ period.date, period.status ] }
    end

    def statement(start_on, end_on)
      @family.account_statements.create!(
        source: :paperless, paperless_document_id: rand(1..1_000_000), account: @account, filename: "s.pdf",
        content_type: "application/pdf", byte_size: 1, checksum: SecureRandom.hex(8),
        period_start_on: start_on, period_end_on: end_on
      )
    end
end
