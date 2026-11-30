# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessConnectionTest < ActiveSupport::TestCase
  include PaperlessTestHelper

  setup do
    @family = families(:dylan_family)
  end

  test "defaults to the Paperless container address" do
    connection = @family.build_paperless_connection(base_url: "")
    connection.validate
    assert_equal "http://paperless-ngx:8000", connection.base_url
  end

  test "accepts http and https addresses only, never cloud metadata hosts" do
    [ "http://paperless-ngx:8000", "https://paperless.example.com/" ].each do |url|
      assert @family.build_paperless_connection(base_url: url).valid?, url
    end
    [ "ftp://paperless", "http://user:pass@paperless", "http://169.254.169.254", "javascript:alert(1)", "http://paperless?x=1" ].each do |url|
      assert_not @family.build_paperless_connection(base_url: url).valid?, url
    end
  end

  test "stores the token encrypted" do
    skip "Active Record encryption is not configured" unless PaperlessConnection.encryption_ready?

    connection = create_paperless_connection(@family)
    raw = PaperlessConnection.connection.select_value("SELECT api_token FROM paperless_connections WHERE id = #{PaperlessConnection.connection.quote(connection.id)}")
    assert_not_includes raw, PAPERLESS_TOKEN
    assert_equal PAPERLESS_TOKEN, connection.reload.api_token
  end

  test "is active only when self-hosted, enabled and given a token" do
    connection = create_paperless_connection(@family)
    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)
    assert_not connection.active?

    enable_paperless_self_hosting
    assert connection.active?
    connection.enabled = false
    assert_not connection.active?
  end

  test "builds document links from the configured address" do
    connection = create_paperless_connection(@family)
    assert_equal "#{PAPERLESS_URL}/documents/12/details", connection.document_url(12)
    assert_nil connection.document_url(nil)
  end
end
