# frozen_string_literal: true

# Turns the balances printed on an investment account's statements into
# reconciliation valuations, so the account's balance history passes through
# the statement figures. A linked account's history is otherwise worked out
# backwards from today, which drifts when the provider sends little history
# (Plaid: 24 months of trades, no past prices for plan funds) and stops where
# the provider's history stops.
#
# - Each statement's closing balance becomes a valuation on its period end;
#   its opening balance one on the day before its period start, unless another
#   statement already closes on that day.
# - The valuations are Sure's own (source "account_statement") and follow the
#   statements: a changed balance updates the valuation, a statement that goes
#   (or loses its balance) takes its valuation with it.
# - A day that already has a valuation from anyone else keeps it.
# - What was written is recorded on the statement, so a valuation someone
#   edited is left alone, and one someone deleted is not written again while
#   the statement's figure stays the same.
class AccountStatement::BalanceAnchors
  SOURCE = "account_statement"
  RECORD_KEY = "balance_anchors"
  NAME = "Statement balance"

  attr_reader :account

  def self.eligible?(account)
    account.present? && account.accountable_type == "Investment"
  end

  def initialize(account)
    @account = account
  end

  # Returns true when a valuation was created, changed or removed.
  def sync!
    return false unless self.class.eligible?(account)

    changed = false
    existing = anchor_entries.index_by(&:date)
    claimed = Set.new

    points_by_statement.each do |statement, points|
      written = statement.sanitized_parser_output.to_h[RECORD_KEY].to_h
      now_written = {}

      points.each do |date, amount|
        next if claimed.include?(date)

        claimed << date
        key = date.iso8601
        previous = written[key]
        entry = existing[date]

        if entry
          if previous && entry.amount.to_d != previous.to_d
            now_written[key] = previous # edited in Sure: theirs now
            next
          end

          if entry.amount.to_d != amount.to_d
            entry.update!(amount: amount, external_id: external_id(statement, date))
            changed = true
          end
          now_written[key] = amount.to_d.to_s
        else
          if previous && previous.to_d == amount.to_d
            now_written[key] = previous # deleted in Sure while the figure stayed the same
            next
          end
          next if other_valuation_on?(date)

          create_anchor!(date, amount, statement)
          changed = true
          now_written[key] = amount.to_d.to_s
        end
      end

      record!(statement, now_written) if now_written != written
    end

    existing.each do |date, entry|
      next if claimed.include?(date)

      entry.destroy!
      changed = true
    end

    changed
  end

  private
    def anchor_entries
      account.entries.where(entryable_type: "Valuation", source: SOURCE)
    end

    def statements
      account.account_statements
        .where(review_status: "linked")
        .where.not(period_start_on: nil)
        .where.not(period_end_on: nil)
        .order(:period_end_on, :created_at)
        .select { |statement| statement.statement_currency.to_s.casecmp?(account.currency.to_s) }
    end

    # Closing balances claim their days before opening balances do, so where
    # one statement ends and the next begins the closing figure is used.
    def points_by_statement
      list = statements
      points = list.to_h { |statement| [ statement, [] ] }
      list.each do |statement|
        points[statement] << [ statement.period_end_on, statement.closing_balance ] if usable?(statement.closing_balance, statement.period_end_on)
      end
      list.each do |statement|
        date = statement.period_start_on - 1.day
        points[statement] << [ date, statement.opening_balance ] if usable?(statement.opening_balance, date)
      end
      points
    end

    def usable?(amount, date)
      return false if amount.nil? || date.nil? || date > Date.current
      # The reverse calculation starts at the provider's current anchor; a
      # valuation on or after it would have no effect.
      return false if account.linked? && account.has_current_anchor? && date >= account.current_anchor_date

      true
    end

    def other_valuation_on?(date)
      account.entries.where(entryable_type: "Valuation", date: date).where("source IS NULL OR source <> ?", SOURCE).exists?
    end

    def create_anchor!(date, amount, statement)
      account.entries.create!(
        date: date,
        amount: amount,
        currency: account.currency,
        name: NAME,
        source: SOURCE,
        external_id: external_id(statement, date),
        entryable: Valuation.new(kind: "reconciliation")
      )
    end

    # Unique per account and source, and a statement may own two days.
    def external_id(statement, date)
      "account_statement:#{statement.id}:#{date.iso8601}"
    end

    # Kept out of validations and callbacks: recording what was written must
    # not count as a statement change and ask for another sync.
    def record!(statement, written)
      output = statement.sanitized_parser_output.to_h
      output = written.empty? ? output.except(RECORD_KEY) : output.merge(RECORD_KEY => written)
      statement.update_column(:sanitized_parser_output, output)
    end
end
