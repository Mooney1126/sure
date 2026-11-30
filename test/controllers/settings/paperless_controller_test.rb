# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class Settings::PaperlessControllerTest < ActionDispatch::IntegrationTest
  include PaperlessTestHelper

  setup do
    ensure_tailwind_build
    enable_paperless_self_hosting
    @family = families(:dylan_family)
    sign_in @admin = users(:family_admin)
  end

  test "shows the settings with the default address" do
    get settings_paperless_url

    assert_response :success
    assert_select "input[name='paperless_connection[base_url]'][value='#{PaperlessConnection::DEFAULT_BASE_URL}']"
    assert_select "a, button", text: I18n.t("settings.paperless.show.test_connection"), count: 0
  end

  test "is for admins only" do
    sign_in users(:family_member)

    get settings_paperless_url
    assert_redirected_to accounts_path

    patch settings_paperless_url, params: { paperless_connection: { api_token: "x", enabled: "1" } }
    assert_redirected_to accounts_path
    assert_nil @family.reload.paperless_connection
  end

  test "is not offered outside self-hosting" do
    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)

    get settings_paperless_url
    assert_response :not_found
  end

  test "saves the token without ever showing it" do
    patch settings_paperless_url, params: { paperless_connection: { base_url: PAPERLESS_URL, api_token: PAPERLESS_TOKEN, enabled: "1" } }

    assert_redirected_to settings_paperless_url
    connection = @family.reload.paperless_connection
    assert_equal PAPERLESS_TOKEN, connection.api_token
    assert connection.enabled?

    get settings_paperless_url
    assert_response :success
    assert_not_includes response.body, PAPERLESS_TOKEN
    assert_select "input[name='paperless_connection[api_token]'][value='********']"
    assert_includes response.body, I18n.t("settings.paperless.show.api_token_set")
  end

  test "an untouched or blank token field keeps the saved token" do
    create_paperless_connection(@family)

    patch settings_paperless_url, params: { paperless_connection: { base_url: PAPERLESS_URL, api_token: "********", enabled: "0" } }
    patch settings_paperless_url, params: { paperless_connection: { api_token: "" } }

    connection = @family.reload.paperless_connection
    assert_equal PAPERLESS_TOKEN, connection.api_token
    assert_not connection.enabled?
  end

  test "rejects an invalid address" do
    patch settings_paperless_url, params: { paperless_connection: { base_url: "ftp://paperless", api_token: PAPERLESS_TOKEN } }

    assert_redirected_to settings_paperless_url
    assert_nil @family.reload.paperless_connection
  end

  test "shows the last sync error as a warning" do
    create_paperless_connection(@family, last_error: "Paperless is unreachable (ConnectionFailed)", last_error_at: Time.current)

    get settings_paperless_url

    assert_includes response.body, I18n.t("settings.paperless.show.last_error_title")
    assert_includes response.body, "Paperless is unreachable (ConnectionFailed)"
  end

  test "test connection checks the token, fields and tag" do
    connection = create_paperless_connection(@family)
    stub_paperless_schema

    post test_connection_settings_paperless_url

    assert_redirected_to settings_paperless_url
    assert_equal I18n.t("settings.paperless.check.success"), flash[:notice]
    connection.reload
    assert connection.metadata.dig("last_check", "ok")
    assert_equal ACCOUNT_FIELD_ID, connection.field_id(:account)
    assert_equal SURE_TAG_ID, connection.tag_id
    assert_equal 21, connection.document_type_id(:investment)
  end

  test "test connection reports a rejected token" do
    create_paperless_connection(@family)
    stub_request(:get, paperless_url("/api/custom_fields/")).with(query: hash_including({})).to_return(json_response({ detail: "Invalid token." }, status: 401))

    post test_connection_settings_paperless_url

    assert_match "rejected the API token", flash[:alert]
    assert_not_includes flash[:alert], PAPERLESS_TOKEN
  end

  test "missing fields are created only through the explicit button" do
    connection = create_paperless_connection(@family)
    stub_paperless_schema(missing: [ "Period Start" ], tag: false)
    create_field = stub_request(:post, paperless_url("/api/custom_fields/")).to_return(json_response({ id: 30, name: "Period Start", data_type: "date" }, status: 201))
    create_tag = stub_request(:post, paperless_url("/api/tags/")).to_return(json_response({ id: 31, name: "Sure" }, status: 201))

    post test_connection_settings_paperless_url
    assert_equal [ "Period Start", "Sure" ], connection.reload.metadata.dig("last_check", "missing")
    assert_not_requested create_field
    assert_not_requested create_tag

    get settings_paperless_url
    assert_select "button", text: I18n.t("settings.paperless.show.create_fields")

    post create_fields_settings_paperless_url
    assert_requested(:post, paperless_url("/api/custom_fields/")) { |request| JSON.parse(request.body) == { "name" => "Period Start", "data_type" => "date" } }
    assert_requested create_tag
  end

  test "removes the connection" do
    create_paperless_connection(@family)

    delete settings_paperless_url

    assert_redirected_to settings_paperless_url
    assert_nil @family.reload.paperless_connection
  end
end
