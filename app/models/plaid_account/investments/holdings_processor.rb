class PlaidAccount::Investments::HoldingsProcessor
  def initialize(plaid_account, security_resolver:, currency: nil)
    @plaid_account = plaid_account
    @security_resolver = security_resolver
    @currency = currency
  end

  def process
    # Every holding of one sync goes on one date, the snapshot's, whatever its
    # own price date: the quantities are all as of this sync, and the readers
    # of current holdings take the provider rows on a single date.
    snapshot_date = plaid_account.holdings_snapshot_date
    capture_unparseable_price_dates(snapshot_date)

    current = positions
    current.each do |position|
      import_adapter.import_holding(
        security: position[:security],
        quantity: position[:quantity],
        amount: position[:amount],
        currency: position[:currency],
        date: snapshot_date,
        price: position[:price],
        account_provider_id: plaid_account.account_provider&.id,
        source: "plaid",
        delete_future_holdings: false  # Plaid doesn't allow holdings deletion
      )
    end

    retire_rows_after(snapshot_date)
    retire_securities_missing_on(snapshot_date, current.map { |position| position[:security].id })
    record_offline_prices(current, snapshot_date)
  end

  private
    attr_reader :plaid_account, :security_resolver

    # A snapshot can be dated before the last one (that sync had no usable
    # price date and landed on today). Plaid's own rows after it would stay the
    # newest provider date and hide this snapshot, so they go once it is
    # written. A correction the user made on one moves to the snapshot row
    # first, oldest row first so the latest wins. Other providers' rows, and
    # rows with no provider, are kept.
    # The snapshot is complete for its date: a security this provider holds on
    # that date and no longer sends (sold, or resolved to another security,
    # as a plan fund once priced as its proxy was) is removed, unless a user
    # locked it. Earlier snapshot dates are left as they were.
    def retire_securities_missing_on(snapshot_date, security_ids)
      account_provider_id = plaid_account.account_provider&.id
      return if account_provider_id.nil? || security_ids.empty?

      Holding.where(account_provider_id: account_provider_id, date: snapshot_date)
        .where.not(security_id: security_ids)
        .where(security_locked: false, cost_basis_locked: false)
        .delete_all

      # The daily rows the holdings calculator stored for a security that is
      # no longer held stay unless removed: linked accounts are recalculated
      # backwards from the snapshot, which only rewrites the securities it
      # still has. A security still showing on or after the snapshot date,
      # absent from the snapshot and with no trades left, loses them. Rows of
      # positions closed before the snapshot date are left as history.
      # Held means: in this snapshot, traded, or held through any provider on
      # the account (another provider may hold a security this one doesn't).
      kept = security_ids | account.trades.distinct.pluck(:security_id) |
        account.holdings.where.not(account_provider_id: nil).distinct.pluck(:security_id)
      orphaned = account.holdings.where(account_provider_id: nil).where("date >= ?", snapshot_date)
        .where.not(security_id: kept).distinct.pluck(:security_id)
      return if orphaned.empty?

      account.holdings.where(security_id: orphaned, account_provider_id: nil, security_locked: false, cost_basis_locked: false).delete_all
    end

    # A security no market data provider prices (a 401(k)'s own funds, offline
    # plan tickers) has no price history, so between syncs its value could only
    # be carried flat. Each sync stores the institution's price for it on that
    # price's own date, building a history the holdings calculator reads.
    # Securities with market data are left to their provider. A real price
    # already stored for the date (a manual import, an earlier sync) is kept;
    # only a carried-forward or provisional one is replaced.
    def record_offline_prices(positions, snapshot_date)
      positions.each do |position|
        security = position[:security]
        next unless security.offline? && position[:price].to_d.positive?

        date = position[:price_date] || snapshot_date
        next if date > Date.current

        record = Security::Price.find_or_initialize_by(security: security, date: date, currency: position[:currency])
        next if record.persisted? && !record.carried_forward? && !record.provisional?

        record.update!(price: position[:price], carried_forward: false, provisional: false)
      rescue ActiveRecord::RecordNotUnique
        next
      end
    end

    def plaid_holding_date(value)
      return nil if value.blank?

      Date.parse(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    def retire_rows_after(snapshot_date)
      account_provider_id = plaid_account.account_provider&.id
      return if account_provider_id.nil?

      # Read through the provider link, so a sync with no holdings to write
      # leaves plaid_account.current_account unloaded, as it was, for the
      # balance anchor the processor sets after this runs.
      later = Holding.where(account_provider_id: account_provider_id).where("date > ?", snapshot_date)
      later.where("security_locked OR cost_basis_locked").order(:date, :id).each do |holding|
        import_adapter.carry_corrections_back(from: holding, date: snapshot_date)
      end
      later.delete_all
    end

    # A price date that cannot be read is left out of the snapshot date, and
    # with nothing else usable the sync lands on today. Recorded once per sync,
    # where support can see why.
    def capture_unparseable_price_dates(snapshot_date)
      unparseable = plaid_account.unparseable_holding_price_dates
      return if unparseable.empty?

      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Plaid holdings carried unparseable price dates; they were left out of the snapshot date",
        source: self.class.name,
        provider_key: "plaid",
        family: account&.family,
        account: account,
        account_provider: plaid_account.account_provider,
        metadata: { unparseable_dates: unparseable.first(5).map(&:to_s), count: unparseable.size, snapshot_date: snapshot_date.iso8601 }
      )
    end

    # One position per security and currency. A 401(k) reports a row per
    # money source (pre-tax, after-tax, match, profit sharing) for the same
    # fund, and a holding is stored once per security, date and currency, so
    # the rows are summed here; imported one by one, each would overwrite the
    # last. Two Plaid securities that resolve to the same security (a proxy)
    # are summed the same way.
    def positions
      grouped = holdings.each_with_object({}) do |plaid_holding, positions|
        security = security_resolver.resolve(plaid_security_id: plaid_holding["security_id"]).security
        next if security.nil?

        quantity = parse_decimal(plaid_holding["quantity"])
        price = parse_decimal(plaid_holding["institution_price"])
        next if quantity.nil? || price.nil?

        currency = plaid_holding["iso_currency_code"] || @currency || account.currency
        price_date = plaid_holding_date(plaid_holding["institution_price_as_of"])
        position = positions[[ security.id, currency ]] ||= { security: security, currency: currency, quantity: BigDecimal("0"), amount: BigDecimal("0"), price: price, price_date: price_date }
        position[:quantity] += quantity
        # BigDecimal arithmetic, so the amount has no floating point drift
        position[:amount] += quantity * price
      end

      grouped.values.each do |position|
        # The rows of one fund carry the same price; a summed quantity of zero
        # keeps it rather than dividing by zero.
        position[:price] = position[:amount] / position[:quantity] unless position[:quantity].zero?
      end
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def account
      plaid_account.current_account
    end

    def holdings
      plaid_account.raw_holdings_payload&.[]("holdings") || []
    end

    def parse_decimal(value)
      return nil if value.nil?

      case value
      when BigDecimal
        value
      when String
        BigDecimal(value)
      when Numeric
        BigDecimal(value.to_s)
      else
        nil
      end
    rescue ArgumentError => e
      Rails.logger.error("Failed to parse Plaid holding decimal value: #{value.inspect} - #{e.message}")
      nil
    end
end
