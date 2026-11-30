# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessConnection::SyncerTest < ActiveSupport::TestCase
  include PaperlessTestHelper
  include ActiveJob::TestHelper

  setup do
    enable_paperless_self_hosting
    @family = families(:dylan_family)
    @connection = create_paperless_connection(@family)
  end

  test "the family sync runs the Paperless step after the accounts" do
    assert_enqueued_with(job: PaperlessSyncJob, args: [ @family ]) do
      Family::Syncer.new(@family).perform_post_sync
    end
  end

  test "the family sync skips Paperless when the connection is off" do
    @connection.update!(enabled: false)

    assert_no_enqueued_jobs(only: PaperlessSyncJob) do
      Family::Syncer.new(@family).perform_post_sync
    end
  end

  test "a Paperless outage is recorded, logged without the token and does not raise" do
    stub_request(:get, paperless_url("/api/custom_fields/")).with(query: hash_including({})).to_raise(Errno::ECONNREFUSED)

    assert_difference -> { DebugLogEntry.where(category: "paperless", level: "error").count }, 1 do
      PaperlessSyncJob.perform_now(@family)
    end

    @connection.reload
    assert_includes @connection.last_error, "unreachable"
    assert @connection.last_error_at.present?
    assert_nil @connection.sync_started_at
    entry = DebugLogEntry.where(category: "paperless").last
    assert_not_includes entry.metadata.to_json, PAPERLESS_TOKEN
    assert_not_includes entry.message, PAPERLESS_TOKEN
  end

  test "a family sync with a failing Paperless still completes" do
    stub_request(:get, paperless_url("/api/custom_fields/")).with(query: hash_including({})).to_return(json_response({ detail: "boom" }, status: 500))
    sync = Sync.create!(syncable: @family)
    Family.any_instance.stubs(:sync_trial_status!)
    Family::Syncer.any_instance.stubs(:child_syncables).returns([])

    perform_enqueued_jobs(only: PaperlessSyncJob) do
      sync.perform
    end

    assert sync.reload.completed?
    assert_includes @connection.reload.last_error, "500"
  end

  test "missing fields are reported as a setup error" do
    stub_paperless_schema(missing: [ "Period End" ])

    result = PaperlessConnection::Syncer.new(@connection).sync

    assert_equal :failed, result.status
    assert_includes @connection.reload.last_error, "Period End"
  end

  test "a successful sync clears the last error" do
    @connection.update!(last_error: "old", last_error_at: 1.day.ago)
    stub_paperless_schema(options: @family.accounts.where(status: %w[active disabled]).order(:created_at).map { |a| { id: a.id, label: PaperlessConnection::AccountOptions.new(@connection, client: nil).label_for(a) } })
    stub_paperless_documents([])

    result = PaperlessConnection::Syncer.new(@connection).sync

    assert_equal :ok, result.status
    @connection.reload
    assert_nil @connection.last_error
    assert @connection.last_synced_at.present?
  end

  test "only one sync runs at a time" do
    assert @connection.claim_sync!

    assert_equal :busy, PaperlessConnection::Syncer.new(@connection).sync.status
    assert_not_requested :get, %r{paperless\.test}
  end
end
