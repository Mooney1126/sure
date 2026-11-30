# frozen_string_literal: true

require "test_helper"

class Api::V1::CapabilitiesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.api_keys.active.destroy_all
    @api_key = ApiKey.create!(user: @user, name: "Capabilities reader", scopes: [ "read" ],
                              source: "web", display_key: "caps_#{SecureRandom.hex(8)}")
  end

  test "lists the server's API features" do
    get api_v1_capabilities_url, headers: api_headers(@api_key)

    assert_response :success
    assert_equal Api::V1::CapabilitiesController::FEATURES, response.parsed_body["features"]
    assert_includes response.parsed_body["features"], "budget_write"
    assert_includes response.parsed_body["features"], "retirement_projection_methods"
  end

  test "requires authentication" do
    get api_v1_capabilities_url

    assert_response :unauthorized
  end

  test "requires read scope" do
    @api_key.update_columns(scopes: [])
    get api_v1_capabilities_url, headers: api_headers(@api_key)

    assert_response :forbidden
  end
end
