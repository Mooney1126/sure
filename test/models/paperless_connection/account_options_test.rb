# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessConnection::AccountOptionsTest < ActiveSupport::TestCase
  include PaperlessTestHelper

  setup do
    enable_paperless_self_hosting
    @family = families(:dylan_family)
    @connection = create_paperless_connection(@family)
    @client = @connection.client
    @options = PaperlessConnection::AccountOptions.new(@connection, client: @client)
  end

  test "adds an option per account, renames labels and keeps options it does not own" do
    investment = accounts(:investment)
    investment.update!(institution_name: "Empower")
    foreign_id = SecureRandom.uuid
    existing = [
      { "id" => investment.id, "label" => "Old name" },
      { "id" => foreign_id, "label" => "Deleted account" }
    ]
    stub_paperless_options_update

    updated = @options.sync(account_field_json(existing).deep_stringify_keys)

    by_id = updated.to_h { |option| [ option["id"], option["label"] ] }
    assert_equal "Robinhood Brokerage Account (Empower)", by_id[investment.id]
    assert_equal "Deleted account", by_id[foreign_id]
    assert_equal accounts(:depository).name, by_id[accounts(:depository).id]
    assert_equal @family.accounts.where(status: %w[active disabled]).count + 1, updated.size

    sent = nil
    assert_requested(:patch, paperless_url("/api/custom_fields/#{ACCOUNT_FIELD_ID}/")) { |request| sent = JSON.parse(request.body) }
    assert_nil sent.dig("extra_data", "default_currency"), "the rest of extra_data is sent back as it was"
    assert sent["extra_data"].key?("default_currency")
  end

  test "marks closed accounts and leaves Paperless alone when nothing changed" do
    account = accounts(:depository)
    account.disable!
    label = @options.label_for(account)
    assert_equal "#{account.name} (closed)", label

    current = @family.accounts.where(status: %w[active disabled]).order(:created_at).map { |a| { "id" => a.id, "label" => @options.label_for(a) } }
    @options.sync(account_field_json(current).deep_stringify_keys)

    assert_not_requested :patch, paperless_url("/api/custom_fields/#{ACCOUNT_FIELD_ID}/")
  end

  test "leaves plain-string options of old Paperless versions untouched" do
    @options.sync(account_field_json([ "A", "B" ]).deep_stringify_keys)

    assert_not_requested :patch, paperless_url("/api/custom_fields/#{ACCOUNT_FIELD_ID}/")
  end
end
