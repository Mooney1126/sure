# frozen_string_literal: true

require "test_helper"

class Api::V1::RetirementPlanStreamsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_member)
    @family = @user.family
    @admin = users(:family_admin)
    RetirementPlan.where(user: [ @user, @admin ]).delete_all
    AccountShare.where(user: @user).delete_all

    @user.api_keys.active.destroy_all
    @api_key = ApiKey.create!(user: @user, name: "Streams RW", scopes: [ "read_write" ], source: "web",
                              display_key: "streams_rw_#{SecureRandom.hex(8)}")
    @read_only_key = ApiKey.create!(user: @user, name: "Streams RO", scopes: [ "read" ], source: "mobile",
                                    display_key: "streams_ro_#{SecureRandom.hex(8)}")
  end

  test "creates a manual stream, creating the plan if needed" do
    post api_v1_retirement_plan_streams_url,
         params: { stream: { kind: "income", name: "State pension", annual_amount: 11_500, start_year: 2047, indexed: true } },
         headers: api_headers(@api_key), as: :json

    assert_response :created
    body = response.parsed_body
    plan = RetirementPlan.find_by!(user: @user)
    stream = plan.streams.find(body["id"])
    assert_equal [ "income", "State pension", BigDecimal("11500"), 2047, true, "manual", @family.currency ],
                 [ stream.kind, stream.name, stream.annual_amount, stream.start_year, stream.indexed, stream.source, stream.currency ]
    assert_equal Date.current.iso8601, body["valued_on"]
    assert_not_nil plan.streams_seeded_on
  end

  test "a stream may name its currency and the date its amount is valued on" do
    post api_v1_retirement_plan_streams_url,
         params: { stream: { kind: "one_off", name: "Roof", annual_amount: 20_000, currency: "eur", valued_on: "2026-01-15", start_year: 2030 } },
         headers: api_headers(@api_key), as: :json

    assert_response :created
    assert_equal [ "EUR", "2026-01-15" ], response.parsed_body.values_at("currency", "valued_on")
  end

  test "upstream stream validations refuse a bad stream" do
    post api_v1_retirement_plan_streams_url,
         params: { stream: { kind: "windfall", name: "", annual_amount: 0, start_year: 2040, end_year: 2030 } },
         headers: api_headers(@api_key), as: :json

    assert_response :unprocessable_entity
    errors = response.parsed_body["errors"]
    %w[Kind Name Annual End].each { |field| assert errors.any? { |e| e.start_with?(field) }, "#{field}: #{errors.inspect}" }
  end

  test "stream payloads are checked before the model sees them" do
    [
      { stream: { kind: "expense", name: "X", annual_amount: 1, source: "seeded_loan" } },
      { stream: { kind: "expense", name: "X", annual_amount: 1, currency: "ZZZ" } },
      { stream: { kind: "expense", name: "X", annual_amount: 1, indexed: "sometimes" } },
      { stream: { kind: "expense", name: "X", annual_amount: 1, valued_on: "yesterday" } },
      { stream: { kind: "expense", name: "X", annual_amount: 1, account_id: "nope" } },
      { stream: "expense" },
      {}
    ].each do |params|
      post api_v1_retirement_plan_streams_url, params: params, headers: api_headers(@api_key), as: :json

      assert_response :unprocessable_entity, params.inspect
    end
  end

  test "a stream cannot point at an account outside the user's finances" do
    admins = Account.create!(family: @family, owner: @admin, accountable: Loan.new, name: "Admin's loan", currency: "USD", balance: 1)

    post api_v1_retirement_plan_streams_url,
         params: { stream: { kind: "expense", name: "Repayment", annual_amount: 1, account_id: admins.id } },
         headers: api_headers(@api_key), as: :json

    assert_response :unprocessable_entity
    assert response.parsed_body["errors"].any? { |e| e.start_with?("Account") }
  end

  test "updates a stream" do
    stream = plan.streams.create!(kind: "expense", name: "Travel", annual_amount: 5_000)

    patch api_v1_retirement_plan_stream_url(stream), params: { stream: { annual_amount: 7_500, end_year: 2060 } },
                                                     headers: api_headers(@api_key), as: :json

    assert_response :success
    stream.reload
    assert_equal [ BigDecimal("7500"), 2060, "Travel" ], [ stream.annual_amount, stream.end_year, stream.name ]
    assert_equal 7_500.0, response.parsed_body["annual_amount"]
  end

  test "an invalid update is refused" do
    stream = plan.streams.create!(kind: "expense", name: "Travel", annual_amount: 5_000)

    patch api_v1_retirement_plan_stream_url(stream), params: { stream: { annual_amount: -1 } }, headers: api_headers(@api_key), as: :json

    assert_response :unprocessable_entity
    assert_equal BigDecimal("5000"), stream.reload.annual_amount
  end

  test "deletes a stream" do
    stream = plan.streams.create!(kind: "expense", name: "Travel", annual_amount: 5_000)

    delete api_v1_retirement_plan_stream_url(stream), headers: api_headers(@api_key)

    assert_response :no_content
    assert_not RetirementPlan::Stream.exists?(stream.id)
  end

  test "an unknown stream is not found" do
    plan
    [ SecureRandom.uuid, "not-a-uuid" ].each do |id|
      patch api_v1_retirement_plan_stream_url(id), params: { stream: { name: "X" } }, headers: api_headers(@api_key), as: :json
      assert_response :not_found

      delete api_v1_retirement_plan_stream_url(id), headers: api_headers(@api_key)
      assert_response :not_found
    end
  end

  test "a stream is not found when the user has no plan" do
    delete api_v1_retirement_plan_stream_url(SecureRandom.uuid), headers: api_headers(@api_key)

    assert_response :not_found
  end

  test "another user's stream is not found and is left alone" do
    others = RetirementPlan.create!(user: @admin).streams.create!(kind: "expense", name: "Admin's", annual_amount: 1_000)
    plan

    patch api_v1_retirement_plan_stream_url(others), params: { stream: { name: "Mine now" } }, headers: api_headers(@api_key), as: :json
    assert_response :not_found

    delete api_v1_retirement_plan_stream_url(others), headers: api_headers(@api_key)
    assert_response :not_found
    assert_equal "Admin's", others.reload.name
  end

  test "stream writes need the read_write scope" do
    stream = plan.streams.create!(kind: "expense", name: "Travel", annual_amount: 5_000)

    post api_v1_retirement_plan_streams_url, params: { stream: { kind: "expense", name: "X", annual_amount: 1 } },
                                             headers: api_headers(@read_only_key), as: :json
    assert_response :forbidden

    delete api_v1_retirement_plan_stream_url(stream), headers: api_headers(@read_only_key)
    assert_response :forbidden
    assert RetirementPlan::Stream.exists?(stream.id)
  end

  test "guests cannot write streams" do
    guest = users(:intro_user)
    guest.api_keys.active.destroy_all
    key = ApiKey.create!(user: guest, name: "Guest RW", scopes: [ "read_write" ], source: "web",
                         display_key: "streams_guest_#{SecureRandom.hex(8)}")

    post api_v1_retirement_plan_streams_url, params: { stream: { kind: "expense", name: "X", annual_amount: 1 } },
                                             headers: api_headers(key), as: :json

    assert_response :forbidden
    assert_not RetirementPlan.exists?(user: guest)
  end

  test "stream writes require authentication" do
    post api_v1_retirement_plan_streams_url, params: { stream: { kind: "expense", name: "X", annual_amount: 1 } }, as: :json

    assert_response :unauthorized
  end

  private

    def plan
      @plan ||= RetirementPlan.create!(user: @user)
    end
end
