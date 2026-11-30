# Resolves a Plaid security to an internal Security record, or nil
class PlaidAccount::Investments::SecurityResolver
  UnresolvablePlaidSecurityError = Class.new(StandardError)

  # A security Plaid sends without a ticker (a 401(k) plan's own fund, such as
  # "Target-Date Fund 2050") is tracked under "PLAID:" and a digest of its
  # Plaid security_id. Securities are shared by every family, so the ticker
  # has to name exactly one instrument: Plaid's security_id does, a fund name
  # does not (two plans can each have a "Target-Date Fund 2050" at their own
  # price). The digest keeps Plaid's case-sensitive id intact under the
  # upper-cased ticker, and the prefix keeps it off listed tickers and their
  # prices. Such a security is offline, valued at Plaid's institution price.
  UNTICKERED_PREFIX = "PLAID:"
  UNTICKERED_DIGEST_LENGTH = 16

  def self.untickered_ticker(plaid_security_id)
    "#{UNTICKERED_PREFIX}#{Digest::SHA256.hexdigest(plaid_security_id.to_s)[0, UNTICKERED_DIGEST_LENGTH].upcase}"
  end

  def initialize(plaid_account)
    @plaid_account = plaid_account
    @security_cache = {}
  end

  # Resolves an internal Security record for a given Plaid security ID
  def resolve(plaid_security_id:)
    response = @security_cache[plaid_security_id]
    return response if response.present?

    plaid_security = get_plaid_security(plaid_security_id)

    if plaid_security.nil?
      report_unresolvable_security(plaid_security_id)
      response = Response.new(security: nil, cash_equivalent?: false, brokerage_cash?: false)
    elsif brokerage_cash?(plaid_security)
      response = Response.new(security: nil, cash_equivalent?: true, brokerage_cash?: true)
    else
      security = if plaid_security["ticker_symbol"].present?
        Security::Resolver.new(
          plaid_security["ticker_symbol"],
          exchange_operating_mic: plaid_security["market_identifier_code"]
        ).resolve
      else
        untickered_security(plaid_security)
      end

      response = Response.new(
        security: security,
        cash_equivalent?: cash_equivalent?(plaid_security),
        brokerage_cash?: false
      )
    end

    @security_cache[plaid_security_id] = response

    response
  end

  private
    attr_reader :plaid_account, :security_cache

    Response = Struct.new(:security, :cash_equivalent?, :brokerage_cash?, keyword_init: true)

    def securities
      plaid_account.raw_holdings_payload&.dig("securities") || []
    end

    # The security itself when it has a ticker. Without one, a related
    # security that has a ticker stands in for it: the one its
    # proxy_security_id names, or one naming it as proxy (common with options
    # contracts and their underlying). Failing both, the untickered security
    # itself, tracked offline. Nil only when Plaid did not send the security.
    def get_plaid_security(plaid_security_id)
      security = securities.find { |s| s["security_id"] == plaid_security_id }

      # A security Plaid sends is used as itself, even without a ticker. Its
      # proxy_security_id names a public fund with a similar mix, not the same
      # fund: a plan's collective trust has its own unit price, so pricing it
      # as the proxy (market prices for a different share) misvalues it.
      return security if security.present?

      securities.find { |s| s["proxy_security_id"] == plaid_security_id && s["ticker_symbol"].present? }
    end

    # Reused on every sync and by every family whose Plaid data names the same
    # security_id. An existing row is taken as it stands, as other providers
    # do with shared offline securities, apart from filling a blank name. The
    # savepoint keeps a lost create race from aborting the import around it.
    def untickered_security(plaid_security)
      ticker = self.class.untickered_ticker(plaid_security["security_id"])
      name = plaid_security["name"].to_s.strip.presence || ticker

      security = Security.find_by(ticker: ticker) || Security.transaction(requires_new: true) do
        Security.create!(ticker: ticker, name: name, offline: true)
      end
      security.update!(name: name) if security.name.blank?
      security
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      Security.find_by!(ticker: ticker)
    end

    def report_unresolvable_security(plaid_security_id)
      Sentry.capture_exception(UnresolvablePlaidSecurityError.new("Could not resolve Plaid security from provided data")) do |scope|
        scope.set_context("plaid_security", {
          plaid_security_id: plaid_security_id
        })
      end

      account = plaid_account.current_account
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Plaid referenced a security it did not send; its holdings and trades were skipped",
        source: self.class.name,
        provider_key: "plaid",
        family: account&.family,
        account: account,
        account_provider: plaid_account.account_provider,
        metadata: { plaid_security_id: plaid_security_id }
      )
    end

    # Plaid treats "brokerage cash" differently than us.  Internally, Sure treats "brokerage cash"
    # as "uninvested cash" (i.e. cash that doesn't have a corresponding Security and can be withdrawn).
    #
    # Plaid treats everything as a "holding" with a corresponding Security.  For example, "brokerage cash" (USD)
    # in Plaids data model would be represented as:
    #
    # - A Security with ticker `CUR:USD`
    # - A holding, linked to the `CUR:USD` Security, with an institution price of $1
    #
    # Internally, we store brokerage cash balance as `account.cash_balance`, NOT as a holding + security.
    # This allows us to properly build historical cash balances and holdings values separately and accurately.
    #
    # These help identify these "special case" securities for various calculations.
    #
    def known_plaid_brokerage_cash_tickers
      [ "CUR:USD" ]
    end

    def brokerage_cash?(plaid_security)
      return false unless plaid_security["ticker_symbol"].present?
      known_plaid_brokerage_cash_tickers.include?(plaid_security["ticker_symbol"])
    end

    def cash_equivalent?(plaid_security)
      return false unless plaid_security["type"].present?
      plaid_security["type"] == "cash" || plaid_security["is_cash_equivalent"] == true
    end
end
