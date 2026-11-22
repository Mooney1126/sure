class PlaidAccount::Investments::TransactionsProcessor
  SecurityNotFoundError = Class.new(StandardError)

  # Map Plaid investment transaction types to activity labels
  # All values must be valid Transaction::ACTIVITY_LABELS
  PLAID_TYPE_TO_LABEL = {
    "buy" => "Buy",
    "sell" => "Sell",
    "cancel" => "Other",
    "fee" => "Fee",
    "transfer" => "Transfer",
    "dividend" => "Dividend",
    "interest" => "Interest",
    "contribution" => "Contribution",
    "withdrawal" => "Withdrawal",
    "dividend reinvestment" => "Reinvestment",
    "spin off" => "Other",
    "split" => "Other"
  }.freeze

  # Plaid reports dividends, reinvestments and interest as subtypes of a broader
  # type (a cash dividend is type "cash"), so these are checked before the type.
  # Keyed by type because the same subtypes appear under other types where the
  # type's label is right: "fee" with subtype "interest" can be margin interest
  # charged. Those types have no entry here and fall back to PLAID_TYPE_TO_LABEL.
  # A "buy" with subtype "contribution" is decided by #contribution_buy_label.
  # Any other "cash" subtype gets no label, so the adapter labels it from its
  # name; a cash contribution or withdrawal stays Other, since its name ("401k
  # contribution") would label it a Contribution.
  PLAID_SUBTYPE_TO_LABEL = {
    "cash" => {
      "dividend" => "Dividend",
      "qualified dividend" => "Dividend",
      "non-qualified dividend" => "Dividend",
      # A fund's capital-gain distribution is income paid in cash, as a dividend is.
      "long-term capital gain" => "Dividend",
      "short-term capital gain" => "Dividend",
      "interest" => "Interest",
      "contribution" => "Other",
      "withdrawal" => "Other"
    },
    "buy" => {
      "dividend reinvestment" => "Reinvestment"
    }
  }.freeze

  SUBTYPE_LABELS = PLAID_SUBTYPE_TO_LABEL.values.flat_map(&:values).uniq.freeze

  def initialize(plaid_account, security_resolver:)
    @plaid_account = plaid_account
    @security_resolver = security_resolver
  end

  def process
    transactions.each do |transaction|
      if cash_transaction?(transaction)
        find_or_create_cash_entry(transaction)
      else
        find_or_create_trade_entry(transaction)
      end
    end
  end

  private
    attr_reader :plaid_account, :security_resolver

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def account
      plaid_account.current_account
    end

    def cash_transaction?(transaction)
      %w[cash fee transfer contribution withdrawal].include?(transaction["type"]&.downcase)
    end

    def find_or_create_trade_entry(transaction)
      resolved_security_result = security_resolver.resolve(plaid_security_id: transaction["security_id"])

      unless resolved_security_result.security.present?
        Sentry.capture_exception(SecurityNotFoundError.new("Could not find security for plaid trade")) do |scope|
          scope.set_tags(plaid_account_id: plaid_account.id)
        end

        return # We can't process a non-cash transaction without a security
      end

      external_id = transaction["investment_transaction_id"]
      return if external_id.blank?

      import_adapter.import_trade(
        external_id: external_id,
        security: resolved_security_result.security,
        quantity: derived_qty(transaction),
        price: transaction["price"],
        amount: derived_qty(transaction) * transaction["price"],
        currency: transaction["iso_currency_code"],
        date: transaction["date"],
        name: transaction["name"],
        source: "plaid",
        activity_label: label_from_plaid_type(transaction)
      )
    end

    def find_or_create_cash_entry(transaction)
      external_id = transaction["investment_transaction_id"]
      return if external_id.blank?

      label = label_from_plaid_type(transaction)
      entry = import_adapter.import_transaction(
        external_id: external_id,
        amount: transaction["amount"],
        currency: transaction["iso_currency_code"],
        date: transaction["date"],
        name: transaction["name"],
        source: "plaid",
        investment_activity_label: label
      )
      relabel_synced_other(entry, label)
    end

    # import_transaction writes a label only onto a blank one. A dividend or
    # interest payment imported before Plaid's subtypes were mapped was stored
    # as Other and would stay Other, out of investment income. Only an Other no
    # one has set or cleared by hand is replaced, and only by a subtype label.
    def relabel_synced_other(entry, label)
      transaction = entry&.entryable
      return unless transaction.is_a?(Transaction)
      return if entry.protected_from_sync?
      return unless SUBTYPE_LABELS.include?(label)
      return unless transaction.investment_activity_label == "Other"
      return if transaction.locked?(:investment_activity_label)

      transaction.update!(investment_activity_label: label)
    end

    def label_from_plaid_type(transaction)
      plaid_type = transaction["type"]&.downcase
      plaid_subtype = transaction["subtype"]&.downcase

      return contribution_buy_label if plaid_type == "buy" && plaid_subtype == "contribution"

      subtype_label = PLAID_SUBTYPE_TO_LABEL.dig(plaid_type, plaid_subtype)
      return subtype_label if subtype_label
      return unmapped_cash_label(transaction) if plaid_type == "cash"

      PLAID_TYPE_TO_LABEL[plaid_type] || "Other"
    end

    # A buy with subtype "contribution" is money arriving from outside when
    # nothing else records it: a 401(k) reports each payroll, match or profit
    # sharing contribution only as a buy of the plan's fund, with no cash leg.
    # Labelled Contribution, it counts as money added. Where the account also
    # has a cash contribution row (Plaid's sandbox pairs one with every such
    # buy), that row is the inflow and the buy stays a Buy, so the same money
    # is not counted twice.
    def contribution_buy_label
      return @contribution_buy_label if defined?(@contribution_buy_label)

      @contribution_buy_label = transactions.any? { |t| contribution_cash_leg?(t) } ? "Buy" : "Contribution"
    end

    def contribution_cash_leg?(transaction)
      plaid_type = transaction["type"]&.downcase
      plaid_type == "contribution" || (plaid_type == "cash" && transaction["subtype"]&.downcase == "contribution")
    end

    # Left unlabelled so the adapter can label it from the name, except where
    # that name reads as a contribution: Plaid sorts contributions into their
    # own subtype, so a 401k-style name under any other cash subtype, such as
    # a distribution, is not one.
    def unmapped_cash_label(transaction)
      "Other" if import_adapter.detect_activity_label(transaction["name"], transaction["amount"]) == "Contribution"
    end

    def transactions
      plaid_account.raw_holdings_payload&.dig("transactions") || []
    end

    # Plaid unfortunately returns incorrect signage on some `quantity` values. They claim all "sell" transactions
    # are negative signage, but we have found multiple instances of production data where this is not the case.
    #
    # This method attempts to use several Plaid data points to derive the true quantity with the correct signage.
    def derived_qty(transaction)
      reported_qty = transaction["quantity"]
      abs_qty = reported_qty.abs
      plaid_type = transaction["type"]&.downcase

      if plaid_type == "sell" || transaction["amount"] < 0
        -abs_qty
      elsif plaid_type == "buy" || transaction["amount"] > 0
        abs_qty
      else
        reported_qty
      end
    end
end
