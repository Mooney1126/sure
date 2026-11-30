# frozen_string_literal: true

require "test_helper"

class Api::V1::RetirementPlansControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_member)
    @family = @user.family
    @admin = users(:family_admin)
    RetirementPlan.where(user: [ @user, @admin ]).delete_all
    # Fixture shares would put the admin's accounts into the member's
    # finances; eligibility here is made only of what each test adds.
    AccountShare.where(user: @user).delete_all

    @user.api_keys.active.destroy_all
    @api_key = ApiKey.create!(user: @user, name: "Retirement RW", scopes: [ "read_write" ], source: "web",
                              display_key: "retire_rw_#{SecureRandom.hex(8)}")
    @read_only_key = ApiKey.create!(user: @user, name: "Retirement RO", scopes: [ "read" ], source: "mobile",
                                    display_key: "retire_ro_#{SecureRandom.hex(8)}")
  end

  # --- show -----------------------------------------------------------------

  test "shows the defaults, unsaved, when the user has no plan" do
    get api_v1_retirement_plan_url, headers: api_headers(@read_only_key)

    assert_response :success
    body = response.parsed_body
    assert_nil body["id"]
    assert_equal false, body["persisted"]
    assert_equal 0, body["lock_version"]
    assert_equal 0.04, body["safe_withdrawal_rate"]
    assert_equal 0.05, body["expected_annual_return"]
    assert_nil body["savings_rate"]
    assert_equal 90, body["end_age"]
    assert_equal 0.03, body["inflation_rate"]
    assert_equal "traditional", body["mode"]
    assert_equal 0.12, body["return_volatility"]
    assert_equal 0.9, body["success_target"]
    assert_equal [ "historical", 0.6, 0.001, "constant", nil, false ],
                 body.values_at("projection_method", "stock_share", "annual_fee", "withdrawal_strategy", "spending_floor", "custom_returns")
    assert_equal [], body["streams"]
    assert_equal [], body["funding_account_ids"]
    assert_equal({ "schema_version" => 1, "settings" => {} }, body["client_settings"])
    assert_equal @family.currency, body["currency"]
    assert_not RetirementPlan.exists?(user: @user), "reading must not create a plan"
  end

  test "shows the saved plan with its streams, funding accounts and client settings" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 95, mode: "fire", savings_rate: 0.2,
                                  retirement_date: Date.new(2040, 6, 1))
    stream = plan.streams.create!(kind: "income", name: "Pension", annual_amount: 12_000, start_year: 2047)
    account = own_account
    plan.funding_links.create!(account: account)
    RetirementPlan::ClientSetting.create!(retirement_plan: plan, settings: { "rule" => "guardrails" }, lock_version: 3)

    get api_v1_retirement_plan_url, headers: api_headers(@read_only_key)

    assert_response :success
    body = response.parsed_body
    assert_equal plan.id, body["id"]
    assert_equal true, body["persisted"]
    assert_equal 3, body["lock_version"]
    assert_equal [ 1980, 95, "fire", 0.2, "2040-06-01" ], body.values_at("birth_year", "end_age", "mode", "savings_rate", "retirement_date")
    assert_equal [ stream.id ], body["streams"].map { |s| s["id"] }
    assert_equal({ "kind" => "income", "name" => "Pension", "annual_amount" => 12_000.0, "start_year" => 2047, "source" => "manual" },
                 body["streams"].first.slice("kind", "name", "annual_amount", "start_year", "source"))
    assert_equal [ account.id ], body["funding_account_ids"]
    assert_equal({ "schema_version" => 1, "settings" => { "rule" => "guardrails" } }, body["client_settings"])
  end

  test "never shows another user's plan" do
    other = RetirementPlan.create!(user: @admin, birth_year: 1950)
    RetirementPlan::ClientSetting.create!(retirement_plan: other, settings: { "stocks" => 0.9 })

    get api_v1_retirement_plan_url, headers: api_headers(@api_key)

    assert_response :success
    assert_equal false, response.parsed_body["persisted"]
    assert_nil response.parsed_body["birth_year"]
    assert_equal({}, response.parsed_body["client_settings"]["settings"])
  end

  test "show requires authentication" do
    get api_v1_retirement_plan_url

    assert_response :unauthorized
  end

  test "show requires the read scope" do
    @read_only_key.update_columns(scopes: [])
    get api_v1_retirement_plan_url, headers: api_headers(@read_only_key)

    assert_response :forbidden
  end

  # --- update ---------------------------------------------------------------

  test "the first change creates the plan, its settings and seeds its streams" do
    patch_plan({ birth_year: 1985, end_age: 95, safe_withdrawal_rate: 0.035, mode: "fire",
                 client_settings: { settings: { stocks: 0.8, rule: "vpw" } } }, lock_version: 0)

    assert_response :success
    body = response.parsed_body
    plan = RetirementPlan.find_by!(user: @user)
    assert_equal plan.id, body["id"]
    assert_equal true, body["persisted"]
    assert_equal 1, body["lock_version"]
    assert_equal [ 1985, 95, BigDecimal("0.035"), "fire" ], [ plan.birth_year, plan.end_age, plan.safe_withdrawal_rate, plan.mode ]
    assert_equal({ "stocks" => 0.8, "rule" => "vpw" }, body["client_settings"]["settings"])
    assert_not_nil plan.streams_seeded_on, "the plan's streams are seeded on its first save"
  end

  test "a partial update changes only what is sent and merges settings key by key" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, inflation_rate: 0.025)
    RetirementPlan::ClientSetting.create!(retirement_plan: plan, lock_version: 4,
                                          settings: { "stocks" => 0.6, "rule" => "constant", "tax_rate" => 0.2 })

    patch_plan({ end_age: 100, client_settings: { settings: { rule: "guardrails", tax_rate: nil, floor: 30_000 } } }, lock_version: 4)

    assert_response :success
    plan.reload
    assert_equal [ 1980, 100, BigDecimal("0.025") ], [ plan.birth_year, plan.end_age, plan.inflation_rate ]
    assert_equal({ "stocks" => 0.6, "rule" => "guardrails", "floor" => 30_000 },
                 RetirementPlan::ClientSetting.find_by!(retirement_plan: plan).settings)
    assert_equal 5, response.parsed_body["lock_version"]
  end

  test "a stale lock version is a conflict carrying the current plan" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980)
    RetirementPlan::ClientSetting.create!(retirement_plan: plan, lock_version: 2, settings: { "stocks" => 0.5 })

    patch_plan({ birth_year: 1990, client_settings: { settings: { stocks: 1 } } }, lock_version: 1)

    assert_response :conflict
    body = response.parsed_body
    assert_equal "conflict", body["error"]
    assert_equal 2, body["retirement_plan"]["lock_version"]
    assert_equal 1980, body["retirement_plan"]["birth_year"]
    assert_equal 1980, plan.reload.birth_year
    assert_equal({ "stocks" => 0.5 }, RetirementPlan::ClientSetting.find_by!(retirement_plan: plan).settings)
  end

  test "creating a plan with a lock version other than 0 is a conflict" do
    patch_plan({ birth_year: 1990 }, lock_version: 3)

    assert_response :conflict
    assert_equal false, response.parsed_body["retirement_plan"]["persisted"]
    assert_not RetirementPlan.exists?(user: @user)
  end

  test "the lock version is required" do
    patch api_v1_retirement_plan_url, params: { retirement_plan: { birth_year: 1990 } }, headers: api_headers(@api_key), as: :json

    assert_response :unprocessable_entity
    assert_includes response.parsed_body["errors"], "lock_version is required"
  end

  test "the end age is held to the planner's bounds" do
    [ 49, 121 ].each do |end_age|
      patch_plan({ end_age: end_age }, lock_version: 0)

      assert_response :unprocessable_entity
      assert_equal "validation_failed", response.parsed_body["error"]
      assert response.parsed_body["errors"].any? { |e| e.start_with?("End age") }, response.parsed_body["errors"].inspect
    end
    assert_not RetirementPlan.exists?(user: @user), "a refused first change creates nothing"
  end

  test "upstream validations refuse bad plan values" do
    patch_plan({ safe_withdrawal_rate: 0, mode: "yolo", birth_year: "abc" }, lock_version: 0)

    assert_response :unprocessable_entity
    errors = response.parsed_body["errors"]
    assert errors.any? { |e| e.start_with?("Safe withdrawal rate") }
    assert errors.any? { |e| e.start_with?("Mode") }
    assert errors.any? { |e| e.start_with?("Birth year") }
  end

  test "an unknown client setting is refused and nothing is saved" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980)

    patch_plan({ birth_year: 1970, client_settings: { settings: { stocks: 0.5, crypto_moonshot: true } } }, lock_version: 0)

    assert_response :unprocessable_entity
    assert response.parsed_body["errors"].any? { |e| e.include?("crypto_moonshot is not a supported setting") }
    assert_equal 1980, plan.reload.birth_year
    assert_not RetirementPlan::ClientSetting.exists?(retirement_plan: plan)
  end

  test "a client setting out of range is refused" do
    patch_plan({ client_settings: { settings: { tax_rate: 0.7, returns_adjustment: -0.03 } } }, lock_version: 0)

    assert_response :unprocessable_entity
    errors = response.parsed_body["errors"]
    assert_includes errors, "Settings tax_rate must be at most 0.6"
    assert_includes errors, "Settings returns_adjustment must be one of 0, -0.01, -0.02"
  end

  test "an unsupported client settings schema version is refused" do
    patch_plan({ client_settings: { schema_version: 2, settings: {} } }, lock_version: 0)

    assert_response :unprocessable_entity
    assert response.parsed_body["errors"].any? { |e| e.start_with?("Schema version") }
  end

  test "unknown plan attributes and server-owned columns are refused" do
    patch_plan({ streams_seeded_on: "2020-01-01" }, lock_version: 0)

    assert_response :unprocessable_entity
    assert_includes response.parsed_body["errors"], "Unknown retirement plan attributes: streams_seeded_on"
  end

  test "an invalid retirement date is refused rather than cleared" do
    patch_plan({ retirement_date: "next spring" }, lock_version: 0)

    assert_response :unprocessable_entity
    assert_includes response.parsed_body["errors"], "retirement_date must be an ISO 8601 date (YYYY-MM-DD)"
  end

  test "a missing retirement_plan object is refused" do
    patch api_v1_retirement_plan_url, params: { lock_version: 0 }, headers: api_headers(@api_key), as: :json

    assert_response :unprocessable_entity
  end

  test "update needs the read_write scope" do
    patch api_v1_retirement_plan_url, params: { retirement_plan: { birth_year: 1990 }, lock_version: 0 },
                                      headers: api_headers(@read_only_key), as: :json

    assert_response :forbidden
    assert_not RetirementPlan.exists?(user: @user)
  end

  test "guests cannot change a plan" do
    guest = users(:intro_user)
    guest.api_keys.active.destroy_all
    key = ApiKey.create!(user: guest, name: "Guest RW", scopes: [ "read_write" ], source: "web",
                         display_key: "retire_guest_#{SecureRandom.hex(8)}")

    patch api_v1_retirement_plan_url, params: { retirement_plan: { birth_year: 1990 }, lock_version: 0 },
                                      headers: api_headers(key), as: :json

    assert_response :forbidden
    assert_not RetirementPlan.exists?(user: guest)
  end

  test "update requires authentication" do
    patch api_v1_retirement_plan_url, params: { retirement_plan: { birth_year: 1990 }, lock_version: 0 }, as: :json

    assert_response :unauthorized
  end

  test "an update changes only the caller's own plan" do
    other = RetirementPlan.create!(user: @admin, birth_year: 1950)

    patch_plan({ birth_year: 1990 }, lock_version: 0)

    assert_response :success
    assert_equal 1950, other.reload.birth_year
    assert_equal 1990, RetirementPlan.find_by!(user: @user).birth_year
  end

  # --- funding accounts -----------------------------------------------------

  test "funding accounts replace the plan's links and an empty list clears them" do
    first = own_account
    second = own_account(accountable: Investment.new)
    put funding_accounts_api_v1_retirement_plan_url, params: { account_ids: [ first.id, second.id ] },
                                                     headers: api_headers(@api_key), as: :json

    assert_response :success
    plan = RetirementPlan.find_by!(user: @user)
    assert_equal [ first.id, second.id ].sort, response.parsed_body["funding_account_ids"].sort
    assert_equal [ first.id, second.id ].sort, plan.funding_links.pluck(:account_id).sort

    put funding_accounts_api_v1_retirement_plan_url, params: { account_ids: [ second.id ] }, headers: api_headers(@api_key), as: :json
    assert_equal [ second.id ], plan.funding_links.reload.pluck(:account_id)

    put funding_accounts_api_v1_retirement_plan_url, params: { account_ids: [] }, headers: api_headers(@api_key), as: :json
    assert_response :success
    assert_equal [], response.parsed_body["funding_account_ids"]
    assert_empty plan.funding_links.reload
  end

  test "only accounts the plan may be funded from can be linked" do
    eligible = own_account
    house = own_account(accountable: Property.new)
    admins = Account.create!(family: @family, owner: @admin, accountable: Depository.new, name: "Admin's", currency: "USD", balance: 1)
    elsewhere = Account.create!(family: families(:empty), owner: users(:empty), accountable: Depository.new,
                                name: "Elsewhere", currency: "USD", balance: 1)

    [ house, admins, elsewhere ].each do |account|
      put funding_accounts_api_v1_retirement_plan_url, params: { account_ids: [ eligible.id, account.id ] },
                                                       headers: api_headers(@api_key), as: :json

      assert_response :unprocessable_entity
      assert_includes response.parsed_body["message"], account.id
    end
    assert_empty RetirementPlan::FundingAccount.where(account: [ eligible, house, admins, elsewhere ])
  end

  test "an account shared into the user's finances can fund the plan" do
    shared = Account.create!(family: @family, owner: @admin, accountable: Depository.new, name: "Joint", currency: "USD", balance: 1)
    AccountShare.create!(account: shared, user: @user, permission: "read_only", include_in_finances: true)

    put funding_accounts_api_v1_retirement_plan_url, params: { account_ids: [ shared.id ] }, headers: api_headers(@api_key), as: :json

    assert_response :success
    assert_equal [ shared.id ], response.parsed_body["funding_account_ids"]
  end

  test "funding account ids must be a list of ids" do
    [ { account_ids: "nope" }, { account_ids: [ "not-a-uuid" ] }, {} ].each do |params|
      put funding_accounts_api_v1_retirement_plan_url, params: params, headers: api_headers(@api_key), as: :json

      assert_response :unprocessable_entity
    end
  end

  test "funding accounts need the read_write scope" do
    put funding_accounts_api_v1_retirement_plan_url, params: { account_ids: [] }, headers: api_headers(@read_only_key), as: :json

    assert_response :forbidden
  end

  # --- projection -----------------------------------------------------------

  test "the projection gives the planner's figures for a plannable plan" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, retirement_date: Date.new(Date.current.year + 15, 1, 1))
    account = own_account(balance: 250_000)
    Balance.create!(account: account, date: Date.current, balance: 250_000, currency: "USD")
    plan.streams.create!(kind: "expense", name: "Living", annual_amount: 40_000)

    get projection_api_v1_retirement_plan_url, headers: api_headers(@read_only_key)

    assert_response :success
    body = response.parsed_body
    assert_equal Date.current.iso8601, body["as_of"]
    assert_equal 250_000.0, body["current_assets"]
    assert_equal plan.retirement_date.year, body["simulation"]["retirement_year"]
    assert_equal Date.current.year, body["simulation"]["rows"].first["year"]
    assert_equal 5_000, body["monte_carlo"]["paths"]
    assert_kind_of Float, body["monte_carlo"]["success_rate"]
    assert_equal %w[p10 p25 p50 p75 p90], body["monte_carlo"]["percentiles"].keys
    assert_nil body["monte_carlo"]["confident_year"]
    assert_nil body["monte_carlo"]["heatmap"]
  end

  test "the projection carries the chance-of-success result" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1970, end_age: 95, retirement_date: Date.new(2035, 1, 1))
    account = own_account(balance: 900_000)
    Balance.create!(account: account, date: Date.current, balance: 900_000, currency: "USD")
    plan.streams.create!(kind: "expense", name: "Living", annual_amount: 36_000)

    get projection_api_v1_retirement_plan_url, headers: api_headers(@read_only_key)

    assert_response :success
    outlook = response.parsed_body["outlook"]
    assert_equal [ "ok", "historical", "historical", "constant", "never_runs_out" ],
                 outlook.values_at("status", "method", "requested_method", "withdrawal_strategy", "success_definition")
    assert_equal [ 2035, 65, 30 ], outlook.values_at("retirement_year", "retirement_age", "retired_years")
    assert_equal (outlook["success_rate"] * 100).floor, outlook["success_percent"]
    assert_equal %w[p10 p50 p90], outlook["percentiles"].keys
    assert_equal outlook["ages"].size, outlook["percentiles"]["p50"].size
    assert_equal Date.current.year - 1970, outlook["ages"].first
    assert_equal 94, outlook["ages"].last
    assert_equal %w[p10 p50], outlook["ending_balance"].keys
    assert_equal [ 1929, 1966, 2000 ], outlook["cohorts"].map { |c| c["start_year"] }
    assert_equal %w[complete depletion_age end_balance start_year through_age through_year], outlook["worst_cohort"].keys.sort
    assert_equal 0.6, outlook["assumptions"]["stock_share"]
    assert_equal 1871, outlook["assumptions"]["data_first_year"]
    assert_in_delta 0.055, outlook["assumptions"]["median_real_return"], 0.01
    assert_nil outlook["confident_year"]
    assert_not_nil response.parsed_body["monte_carlo"], "the legacy Monte Carlo stays"
  end

  test "the projection refuses a success rate when nothing is spent once retired" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1970, end_age: 95, retirement_date: Date.new(2035, 1, 1))
    plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 20_000, end_year: 2034)

    get projection_api_v1_retirement_plan_url, headers: api_headers(@read_only_key)

    outlook = response.parsed_body["outlook"]
    assert_equal "no_retirement_spending", outlook["status"]
    assert_nil outlook["success_rate"]
    assert_nil outlook["success_percent"]
    assert_equal({}, outlook["percentiles"])
  end

  test "in FIRE mode the projection names the confident and median-markets years" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1970, end_age: 95, mode: "fire")
    plan.streams.create!(kind: "expense", name: "Living", annual_amount: 36_000)
    RetirementPlan::Outlook.any_instance.stubs(:search).returns(confident_year: 2036, median_year: 2033)

    get projection_api_v1_retirement_plan_url, headers: api_headers(@read_only_key)

    outlook = response.parsed_body["outlook"]
    assert_equal [ 2036, 2033, 2036 ], outlook.values_at("confident_year", "median_year", "retirement_year")
  end

  test "the projection settings can be set and are shown" do
    patch_plan({ projection_method: "parametric", stock_share: 0.75, annual_fee: 0.002, withdrawal_strategy: "guardrails",
                 spending_floor: 28_000, custom_returns: false }, lock_version: 0)

    assert_response :success
    body = response.parsed_body
    assert_equal [ "parametric", 0.75, 0.002, "guardrails", 28_000.0, false ],
                 body.values_at("projection_method", "stock_share", "annual_fee", "withdrawal_strategy", "spending_floor", "custom_returns")
    plan = RetirementPlan.find_by!(user: @user)
    assert_in_delta plan.effective_expected_return.to_f, body["effective_expected_return"], 1e-9
    assert_in_delta plan.effective_return_volatility.to_f, body["effective_return_volatility"], 1e-9
  end

  test "invalid projection settings are refused and nothing is saved" do
    { projection_method: "tarot", stock_share: 1.2, annual_fee: 0.06, withdrawal_strategy: "yolo", spending_floor: -5 }.each do |key, value|
      patch_plan({ key => value }, lock_version: 0)

      assert_response :unprocessable_entity, key.to_s
      assert_equal "validation_failed", response.parsed_body["error"]
      assert_not RetirementPlan.exists?(user: @user)
    end
  end

  test "an older client's method and stocks settings now drive the projection" do
    patch_plan({ client_settings: { settings: { method: "monte_carlo", stocks: 0.9 } } }, lock_version: 0)

    assert_response :success
    assert_equal [ "parametric", 0.9 ], response.parsed_body.values_at("projection_method", "stock_share")
    assert_equal({ "method" => "monte_carlo", "stocks" => 0.9 }, response.parsed_body["client_settings"]["settings"])
  end

  test "setting an expected return turns custom returns on, as an older client expects" do
    patch_plan({ expected_annual_return: 0.07 }, lock_version: 0)

    assert_equal [ true, 0.07 ], response.parsed_body.values_at("custom_returns", "effective_expected_return")
  end

  test "the projection of a plan with no birth year has no path" do
    get projection_api_v1_retirement_plan_url, headers: api_headers(@read_only_key)

    assert_response :success
    body = response.parsed_body
    assert_equal false, body["persisted"]
    assert_nil body["simulation"]
    assert_nil body["fire_solution"]
    assert_nil body["monte_carlo"]
    assert_equal [], body["milestones"]
    assert_nil body["outlook"]
  end

  test "the projection requires the read scope and authentication" do
    get projection_api_v1_retirement_plan_url
    assert_response :unauthorized

    @read_only_key.update_columns(scopes: [])
    get projection_api_v1_retirement_plan_url, headers: api_headers(@read_only_key)
    assert_response :forbidden
  end

  private

    def patch_plan(attributes, lock_version:)
      patch api_v1_retirement_plan_url, params: { retirement_plan: attributes, lock_version: lock_version },
                                        headers: api_headers(@api_key), as: :json
    end

    def own_account(accountable: Depository.new, balance: 1_000)
      Account.create!(family: @family, owner: @user, accountable: accountable, name: "Own #{SecureRandom.hex(3)}",
                      currency: "USD", balance: balance)
    end
end
