# frozen_string_literal: true

require "test_helper"

class AccountStatement::BalanceAnchorsTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @account = Account.create!(
      family: @family, owner: users(:family_admin), name: "401(k)", balance: 0, currency: "USD",
      accountable: Investment.new
    )
  end

  test "closing balances become valuations on the period end, the first opening balance the day before its start" do
    statement(Date.new(2026, 1, 1), Date.new(2026, 3, 31), opening: 100, closing: 110)
    statement(Date.new(2026, 4, 1), Date.new(2026, 6, 30), opening: 110, closing: 125)

    assert sync!

    assert_equal({ Date.new(2025, 12, 31) => 100, Date.new(2026, 3, 31) => 110, Date.new(2026, 6, 30) => 125 }, anchors)
    entry = anchor_entries.find_by(date: Date.new(2026, 6, 30))
    assert entry.entryable.reconciliation?
    assert_equal "USD", entry.currency
    assert_not sync!, "a second run changes nothing"
  end

  test "the closing figure wins where one statement ends and the next begins" do
    statement(Date.new(2026, 1, 1), Date.new(2026, 3, 31), closing: 110)
    statement(Date.new(2026, 4, 1), Date.new(2026, 6, 30), opening: 111, closing: 125)

    sync!

    assert_equal 110, anchors[Date.new(2026, 3, 31)]
  end

  test "valuations follow changed and removed statements" do
    first = statement(Date.new(2026, 1, 1), Date.new(2026, 3, 31), closing: 110)
    second = statement(Date.new(2026, 4, 1), Date.new(2026, 6, 30), closing: 125)
    sync!

    first.update!(closing_balance: 115)
    second.destroy!
    assert sync!

    assert_equal({ Date.new(2026, 3, 31) => 115 }, anchors)
  end

  test "a valuation edited in Sure is kept, one deleted is not written again while the figure is unchanged" do
    first = statement(Date.new(2026, 1, 1), Date.new(2026, 3, 31), closing: 110)
    statement(Date.new(2026, 4, 1), Date.new(2026, 6, 30), closing: 125)
    sync!

    anchor_entries.find_by(date: Date.new(2026, 3, 31)).update!(amount: 112)
    anchor_entries.find_by(date: Date.new(2026, 6, 30)).destroy!
    sync!
    assert_equal({ Date.new(2026, 3, 31) => 112 }, anchors)

    first.update!(closing_balance: 120)
    sync!
    assert_equal 112, anchors[Date.new(2026, 3, 31)], "still the edited figure"
  end

  test "a day with someone else's valuation keeps it" do
    @account.entries.create!(date: Date.new(2026, 3, 31), amount: 999, currency: "USD", name: "Manual",
                             entryable: Valuation.new(kind: "reconciliation"))
    statement(Date.new(2026, 1, 1), Date.new(2026, 3, 31), closing: 110)

    assert_not sync!

    assert_empty anchors
    assert_equal 999, @account.entries.valuations.find_by(date: Date.new(2026, 3, 31)).amount
  end

  test "skips other currencies, unlinked statements, future dates and non-investment accounts" do
    statement(Date.new(2026, 1, 1), Date.new(2026, 3, 31), closing: 110, currency: "EUR")
    statement(Date.new(2026, 4, 1), Date.new(2026, 6, 30), closing: 125).update_columns(review_status: "rejected")
    statement(Date.current.beginning_of_month, Date.current.end_of_month + 1.day, closing: 130)
    sync!
    assert_empty anchors

    depository = accounts(:depository)
    assert_not AccountStatement::BalanceAnchors.new(depository).sync!
  end

  test "a statement change asks the account to sync" do
    statement = statement(Date.new(2026, 1, 1), Date.new(2026, 3, 31), closing: 110)

    Account.any_instance.expects(:sync_later).once
    statement.update!(closing_balance: 111)
  end

  test "the account sync puts the statement balance into the history" do
    statement(Date.new(2026, 1, 1), Date.new(2026, 3, 31), closing: 5_000)

    Account::Syncer.new(@account).perform_sync(Sync.create!(syncable: @account))

    assert_equal 5_000, @account.balances.find_by(date: Date.new(2026, 3, 31), currency: "USD").balance
  end

  private
    def sync!
      AccountStatement::BalanceAnchors.new(@account.reload).sync!
    end

    def anchor_entries
      @account.entries.where(entryable_type: "Valuation", source: AccountStatement::BalanceAnchors::SOURCE)
    end

    def anchors
      anchor_entries.order(:date).to_h { |entry| [ entry.date, entry.amount.to_i ] }
    end

    def statement(start_on, end_on, opening: nil, closing: nil, currency: "USD")
      @family.account_statements.create!(
        source: :paperless, paperless_document_id: rand(1..1_000_000), account: @account, filename: "s.pdf",
        content_type: "application/pdf", byte_size: 1, checksum: SecureRandom.hex(8), currency: currency,
        period_start_on: start_on, period_end_on: end_on, opening_balance: opening, closing_balance: closing
      )
    end
end
