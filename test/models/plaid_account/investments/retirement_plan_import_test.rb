require "test_helper"

# A 401(k) as Plaid reports it through a plan recordkeeper: plan funds with no
# ticker (one with a proxy that is missing, one whose proxy has no ticker
# either), plan-only tickers, one holding row per money source, and
# contributions reported only as buys of the plan's funds.
class PlaidAccount::Investments::RetirementPlanImportTest < ActiveSupport::TestCase
  SNAPSHOT_DATE = Date.new(2026, 11, 27)

  setup do
    @plaid_account = plaid_accounts(:one)
    Security.stubs(:search_provider).returns([])
    @esop = Security.create!(ticker: "LMCSTK", name: "LMC Stock Fund", offline: true)
    @vfiax = Security.create!(ticker: "VFIAX", name: "Vanguard 500 Index Admiral", exchange_operating_mic: "XNAS")
    @plaid_account.update!(plaid_type: "investment", plaid_subtype: "401k", current_balance: 596_234, raw_holdings_payload: plan_payload)
  end

  test "an untickered fund resolves to one offline security, reused across syncs" do
    response = new_resolver.resolve(plaid_security_id: "sec_tdf2050")
    security = response.security

    assert_equal PlaidAccount::Investments::SecurityResolver.untickered_ticker("sec_tdf2050"), security.ticker
    assert_match(/\APLAID:[0-9A-F]{16}\z/, security.ticker)
    assert_equal "Target-Date Fund 2050", security.name
    assert security.offline?
    assert_nil security.offline_reason
    assert_nil security.price_provider
    refute response.brokerage_cash?

    assert_no_difference "Security.count" do
      assert_equal security, new_resolver.resolve(plaid_security_id: "sec_tdf2050").security
    end
  end

  test "an untickered fund never reaches the ticker resolver or a price provider" do
    Security::Resolver.expects(:new).never

    security = new_resolver.resolve(plaid_security_id: "sec_lcei").security

    assert security.offline?
    assert_nil security.find_or_fetch_price(date: SNAPSHOT_DATE)
  end

  # A proxy is a public fund with a similar mix, not the same fund: pricing a
  # plan's trust as its proxy misvalued a real target-date fund by more than half.
  test "an untickered security is its own offline security even when its proxy has a ticker" do
    security = new_resolver.resolve(plaid_security_id: "sec_s_and_p_ct").security

    assert_not_equal @vfiax, security
    assert security.offline?
    assert_equal "S&P 500 Collective Trust", security.name
  end

  test "a proxy without a ticker, or missing from the payload, leaves the fund its own security" do
    tdf = new_resolver.resolve(plaid_security_id: "sec_tdf2050").security
    lcei = new_resolver.resolve(plaid_security_id: "sec_lcei").security

    assert_equal "US Large-Cap Equity Index Fund", lcei.name
    assert_not_equal tdf, lcei
  end

  test "the synthetic ticker is stable, depends only on the Plaid id, and tells case-different ids apart" do
    ticker = PlaidAccount::Investments::SecurityResolver.untickered_ticker("sec_tdf2050")

    assert_equal ticker, PlaidAccount::Investments::SecurityResolver.untickered_ticker("sec_tdf2050")
    assert_not_equal ticker, PlaidAccount::Investments::SecurityResolver.untickered_ticker("SEC_TDF2050")
  end

  test "an existing security keeps its name; a blank one is filled" do
    ticker = PlaidAccount::Investments::SecurityResolver.untickered_ticker("sec_tdf2050")
    existing = Security.create!(ticker: ticker, name: nil, offline: true)

    assert_equal existing, new_resolver.resolve(plaid_security_id: "sec_tdf2050").security
    assert_equal "Target-Date Fund 2050", existing.reload.name
  end

  test "a security Plaid did not send is skipped and recorded for support" do
    Sentry.stubs(:capture_exception)

    assert_difference "DebugLogEntry.where(provider_key: 'plaid').count", 1 do
      assert_nil new_resolver.resolve(plaid_security_id: "sec_not_sent").security
    end
  end

  test "holding rows of one fund are summed into one holding" do
    process_investments

    holdings = account.holdings.where(date: SNAPSHOT_DATE)
    esop = holdings.find_by!(security: @esop)
    tdf = holdings.find_by!(security: security_for("sec_tdf2050"))
    lcei = holdings.find_by!(security: security_for("sec_lcei"))

    assert_equal [ BigDecimal("224.468"), BigDecimal("112234"), BigDecimal("500") ], [ esop.qty, esop.amount, esop.price ]
    assert_equal [ BigDecimal("11640"), BigDecimal("291000"), BigDecimal("25") ], [ tdf.qty, tdf.amount, tdf.price ]
    assert_equal [ BigDecimal("1890"), BigDecimal("189000"), BigDecimal("100") ], [ lcei.qty, lcei.amount, lcei.price ]
    assert_equal 4, holdings.count
    assert_equal payload_holdings_total, holdings.sum(:amount)
  end

  test "the account's holdings add up to the balance, with no cash left over" do
    PlaidAccount::Processor.new(@plaid_account).process

    account.reload
    assert_equal BigDecimal("596234"), account.holdings.where(date: SNAPSHOT_DATE).sum(:amount)
    assert_equal 0, account.cash_balance
  end

  test "contributions into untickered funds import as Contribution trades" do
    process_investments

    tdf_trades = Trade.joins(:entry).where(entries: { account_id: account.id }, security: security_for("sec_tdf2050"))
    assert_equal 2, tdf_trades.count
    assert_equal [ "Contribution" ], tdf_trades.distinct.pluck(:investment_activity_label)

    aftertax = entry_for("inv_tdf_aftertax")
    assert_equal "Target-Date Fund 2050 - AFTERTAX CONTRIBUTION", aftertax.name
    assert_equal [ BigDecimal("4"), BigDecimal("25"), BigDecimal("100") ], [ aftertax.trade.qty, aftertax.trade.price, aftertax.amount ]
    assert_equal :external_inflow, classify(aftertax)

    assert_equal "Contribution", entry_for("inv_lcei_pretax").trade.investment_activity_label
    assert_equal "Contribution", entry_for("inv_esop_match").trade.investment_activity_label
    assert_equal "Reinvestment", entry_for("inv_esop_drip").trade.investment_activity_label
    assert_equal "Fee", entry_for("inv_fee").transaction.investment_activity_label
    assert_equal :fee, classify(entry_for("inv_fee"))
  end

  test "every dividend imports, including identical ones from separate money sources" do
    process_investments

    dividends = Transaction.joins(:entry).where(entries: { account_id: account.id }, investment_activity_label: "Dividend")
    assert_equal 6, dividends.count
    assert_equal 6, plan_payload["transactions"].count { |t| t["subtype"] == "dividend" }
  end

  test "a dividend stored as Other by an earlier sync is relabelled Dividend" do
    process_investments
    stale = entry_for("inv_div_q1_pretax").transaction
    stale.update_columns(investment_activity_label: "Other")
    by_hand = entry_for("inv_div_q1_match").transaction
    by_hand.update_columns(investment_activity_label: "Other", locked_attributes: { "investment_activity_label" => Time.current.iso8601 })

    process_investments

    assert_equal "Dividend", stale.reload.investment_activity_label
    assert_equal "Other", by_hand.reload.investment_activity_label
  end

  test "re-syncing repairs an account the earlier import left incomplete, without duplicates" do
    process_investments
    tdf = security_for("sec_tdf2050")
    # What the earlier import left: nothing for the untickered funds
    dropped = Entry.where(account: account, entryable_type: "Trade", entryable_id: Trade.where(security: tdf).select(:id))
    dropped_ids = dropped.pluck(:external_id)
    dropped.destroy_all
    account.holdings.where(security: tdf).delete_all

    assert_difference -> { account.entries.count }, dropped_ids.size do
      process_investments
    end
    assert_equal dropped_ids.sort, account.entries.where(external_id: dropped_ids).pluck(:external_id).sort

    assert_no_difference [ "Entry.count", "Holding.count", "Security.count" ] do
      process_investments
    end
  end

  # The earlier import priced a plan trust as its tickered proxy: its trades and
  # its snapshot holding sat on the proxy's security. A re-sync moves the trades
  # to the fund's own offline security and drops the proxy's snapshot row, so
  # the holdings add up to the balance again.
  test "re-syncing moves a fund off the proxy it was priced as" do
    AccountProvider.create!(account: account, provider: @plaid_account)
    @plaid_account.reload
    process_investments
    trust = security_for("sec_s_and_p_ct")
    provider_id = @plaid_account.account_provider.id
    account.holdings.where(security: trust).update_all(security_id: @vfiax.id)
    account.trades.where(security: trust).update_all(security_id: @vfiax.id)
    # Daily rows the calculator stored for the proxy, as a sync would have.
    account.holdings.create!(security: @vfiax, date: SNAPSHOT_DATE + 1, qty: 10, price: 390, amount: 3900, currency: "USD")
    assert account.holdings.where(security: @vfiax, date: SNAPSHOT_DATE, account_provider_id: provider_id).exists?

    process_investments

    account.reload
    assert_not account.holdings.where(security: @vfiax).exists?, "no snapshot or calculated row stays on the proxy"
    assert_equal BigDecimal("4000"), account.holdings.find_by!(security: trust, date: SNAPSHOT_DATE).amount
    assert_not account.trades.where(security: @vfiax).exists?
    assert_equal BigDecimal("596234"), account.holdings.where(date: SNAPSHOT_DATE).sum(:amount)
  end

  test "a holding the user locked survives a snapshot that no longer sends its security" do
    AccountProvider.create!(account: account, provider: @plaid_account)
    @plaid_account.reload
    process_investments
    locked = account.holdings.create!(security: @vfiax, date: SNAPSHOT_DATE, qty: 1, price: 500, amount: 500, currency: "USD",
                                      account_provider_id: @plaid_account.account_provider.id, security_locked: true)

    process_investments

    assert Holding.exists?(locked.id)
  end

  test "each sync records the institution's price for offline plan funds, building a history" do
    process_investments
    tdf = security_for("sec_tdf2050")

    assert_equal BigDecimal("25"), tdf.prices.find_by!(date: SNAPSHOT_DATE, currency: "USD").price
    assert_equal BigDecimal("400"), security_for("sec_s_and_p_ct").prices.find_by!(date: SNAPSHOT_DATE).price
    assert @esop.prices.exists?(date: SNAPSHOT_DATE), "an offline plan ticker gets its price too"
    assert_not @vfiax.prices.exists?(date: SNAPSHOT_DATE), "a security with market data is left to its provider"

    # The next sync, a day later at a new price, adds a day to the history.
    next_day = SNAPSHOT_DATE + 1
    payload = @plaid_account.raw_holdings_payload.deep_dup
    payload["holdings"].each { |h| h["institution_price_as_of"] = next_day.to_s; h["institution_price"] = 26 if h["security_id"] == "sec_tdf2050" }
    @plaid_account.update!(raw_holdings_payload: payload)
    travel_to(next_day) { process_investments }

    assert_equal [ BigDecimal("25"), BigDecimal("26") ], tdf.prices.where(date: [ SNAPSHOT_DATE, next_day ]).order(:date).pluck(:price)
  end

  test "a real stored price is kept; a carried-forward one is replaced" do
    tdf = new_resolver.resolve(plaid_security_id: "sec_tdf2050").security
    manual = tdf.prices.create!(date: SNAPSHOT_DATE, price: 24.5, currency: "USD")
    lcei = new_resolver.resolve(plaid_security_id: "sec_lcei").security
    carried = lcei.prices.create!(date: SNAPSHOT_DATE, price: 1, currency: "USD", carried_forward: true)

    process_investments

    assert_equal BigDecimal("24.5"), manual.reload.price
    assert_equal BigDecimal("100"), carried.reload.price
    assert_not carried.carried_forward?
  end

  test "a brokerage account with tickered securities and brokerage cash imports as before" do
    @plaid_account.update!(plaid_subtype: "brokerage", current_balance: 1_750, raw_holdings_payload: {
      "securities" => [
        { "security_id" => "sec_cash", "ticker_symbol" => "CUR:USD", "type" => "cash", "is_cash_equivalent" => true },
        { "security_id" => "sec_aapl", "ticker_symbol" => "AAPL", "type" => "equity", "market_identifier_code" => "XNAS" }
      ],
      "holdings" => [
        { "security_id" => "sec_cash", "quantity" => 250.0, "institution_price" => 1.0, "institution_price_as_of" => SNAPSHOT_DATE.to_s, "iso_currency_code" => "USD" },
        { "security_id" => "sec_aapl", "quantity" => 10.0, "institution_price" => 150.0, "institution_price_as_of" => SNAPSHOT_DATE.to_s, "iso_currency_code" => "USD" }
      ],
      "transactions" => [
        buy("inv_aapl_buy", "sec_aapl", "BUY AAPL", 2, 150, subtype: "buy"),
        { "investment_transaction_id" => "inv_aapl_sell", "security_id" => "sec_aapl", "type" => "sell", "subtype" => "sell",
          "quantity" => -1, "price" => 155, "amount" => -155, "iso_currency_code" => "USD", "date" => "2026-11-20", "name" => "SELL AAPL" },
        { "investment_transaction_id" => "inv_deposit", "type" => "cash", "subtype" => "deposit", "quantity" => 0, "price" => 0,
          "amount" => -500, "iso_currency_code" => "USD", "date" => "2026-11-01", "name" => "ACH deposit" }
      ]
    })

    assert_no_difference "Security.where(\"ticker LIKE 'PLAID:%'\").count" do
      PlaidAccount::Processor.new(@plaid_account).process
    end

    account.reload
    assert_equal [ securities(:aapl).id ], account.holdings.where(date: SNAPSHOT_DATE).pluck(:security_id)
    assert_equal 1_500, account.holdings.find_by!(date: SNAPSHOT_DATE).amount
    assert_equal 250, account.cash_balance
    assert_equal "Buy", entry_for("inv_aapl_buy").trade.investment_activity_label
    assert_equal "Sell", entry_for("inv_aapl_sell").trade.investment_activity_label
    # An unmapped cash subtype is left to the adapter's name detector (upstream
    # #5619); "ACH deposit" matches nothing, and FlowClassifier treats nil as Other.
    assert_nil entry_for("inv_deposit").transaction.investment_activity_label
  end

  private

    def new_resolver
      PlaidAccount::Investments::SecurityResolver.new(@plaid_account.reload)
    end

    def process_investments
      resolver = new_resolver
      PlaidAccount::Investments::TransactionsProcessor.new(@plaid_account, security_resolver: resolver).process
      PlaidAccount::Investments::HoldingsProcessor.new(@plaid_account, security_resolver: resolver, currency: "USD").process
    end

    def account
      @plaid_account.current_account
    end

    def security_for(plaid_security_id)
      Security.find_by!(ticker: PlaidAccount::Investments::SecurityResolver.untickered_ticker(plaid_security_id))
    end

    def entry_for(external_id)
      account.entries.find_by!(external_id: external_id, source: "plaid")
    end

    def classify(entry)
      Portfolio::FlowClassifier.new(scope_account_ids: [ entry.account_id ]).classify(entry)
    end

    def payload_holdings_total
      plan_payload["holdings"].sum { |h| BigDecimal(h["quantity"].to_s) * BigDecimal(h["institution_price"].to_s) }
    end

    def plan_payload
      {
        "securities" => [
          { "security_id" => "sec_tdf2050", "ticker_symbol" => nil, "name" => "Target-Date Fund 2050", "type" => "mutual fund",
            "cusip" => nil, "proxy_security_id" => "sec_absent_proxy", "close_price" => 25.0 },
          { "security_id" => "sec_lcei", "ticker_symbol" => nil, "name" => "US Large-Cap Equity Index Fund", "type" => "mutual fund",
            "cusip" => nil, "proxy_security_id" => "sec_lcei_proxy", "close_price" => 100.0 },
          { "security_id" => "sec_lcei_proxy", "ticker_symbol" => nil, "name" => "Large-Cap Index Collective Trust", "type" => "mutual fund" },
          { "security_id" => "sec_s_and_p_ct", "ticker_symbol" => nil, "name" => "S&P 500 Collective Trust", "type" => "mutual fund",
            "proxy_security_id" => "sec_vfiax" },
          { "security_id" => "sec_vfiax", "ticker_symbol" => "VFIAX", "name" => "Vanguard 500 Index Admiral", "type" => "mutual fund",
            "market_identifier_code" => "XNAS" },
          { "security_id" => "sec_esop", "ticker_symbol" => "LMCSTK", "name" => "LMC Stock Fund", "type" => "equity" }
        ],
        "holdings" => [
          *[ 0.012, 0.018, 3.72, 27.624, 193.094 ].map { |qty| holding("sec_esop", qty, 500) },
          *[ 4000, 6000, 1640 ].map { |qty| holding("sec_tdf2050", qty, 25) },
          *[ 1000, 890 ].map { |qty| holding("sec_lcei", qty, 100) },
          holding("sec_s_and_p_ct", 10, 400)
        ],
        "transactions" => [
          buy("inv_tdf_aftertax", "sec_tdf2050", "Target-Date Fund 2050 - AFTERTAX CONTRIBUTION", 4, 25),
          buy("inv_tdf_profitsharing", "sec_tdf2050", "Target-Date Fund 2050 - PROFITSHARING CONTRIBUTION", 2, 25),
          buy("inv_lcei_pretax", "sec_lcei", "US Large-Cap Equity Index Fund - BEFORE TAX CONTRIBUTION", 1, 100),
          buy("inv_esop_match", "sec_esop", "LMC Stock Fund - MATCH CONTRIBUTION", 0.1, 500),
          buy("inv_esop_drip", "sec_esop", "LMC Stock Fund - DIVIDEND REINVESTMENT", 0.01, 500, subtype: "dividend reinvestment"),
          { "investment_transaction_id" => "inv_fee", "security_id" => "sec_tdf2050", "type" => "fee", "subtype" => "account fee",
            "quantity" => 0, "price" => 0, "amount" => 5.0, "iso_currency_code" => "USD", "date" => "2026-11-03", "name" => "Recordkeeping fee" },
          # One cash dividend per money source; two are identical in date and amount
          dividend("inv_div_q1_pretax", "2026-09-30", -1.20),
          dividend("inv_div_q1_aftertax", "2026-09-30", -1.20),
          dividend("inv_div_q1_match", "2026-09-30", -3.40),
          dividend("inv_div_q2_pretax", "2026-06-30", -1.10),
          dividend("inv_div_q2_aftertax", "2026-06-30", -1.15),
          dividend("inv_div_q2_match", "2026-06-30", -3.30)
        ]
      }
    end

    def holding(security_id, quantity, price)
      { "account_id" => "acc_mock_1", "security_id" => security_id, "quantity" => quantity, "institution_price" => price,
        "institution_price_as_of" => SNAPSHOT_DATE.to_s, "iso_currency_code" => "USD" }
    end

    def buy(id, security_id, name, quantity, price, subtype: "contribution")
      { "investment_transaction_id" => id, "security_id" => security_id, "type" => "buy", "subtype" => subtype,
        "quantity" => quantity, "price" => price, "amount" => quantity * price, "iso_currency_code" => "USD",
        "date" => "2026-11-14", "name" => name }
    end

    def dividend(id, date, amount)
      { "investment_transaction_id" => id, "security_id" => "sec_esop", "type" => "cash", "subtype" => "dividend",
        "quantity" => 0, "price" => 0, "amount" => amount, "iso_currency_code" => "USD", "date" => date, "name" => "LMC Stock Fund - DIVIDEND" }
    end
end
