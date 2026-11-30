# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessConnection::UploaderTest < ActiveSupport::TestCase
  include PaperlessTestHelper

  TASK_ID = "5b7c1c1e-1a2b-4c3d-9e8f-0a1b2c3d4e5f"

  setup do
    enable_paperless_self_hosting
    @family = families(:dylan_family)
    @account = accounts(:investment)
    @account.update!(institution_name: "Empower")
    @connection = create_paperless_connection(@family)
    stub_paperless_schema(options: [ { id: @account.id, label: @account.name } ])
    stub_paperless_options_update
    stub_paperless_documents([])
    stub_request(:get, paperless_url("/api/correspondents/")).with(query: hash_including("name__iexact" => "Empower"))
      .to_return(json_response(paperless_page([ { id: 5, name: "Empower" } ])))
    @statement = AccountStatement.create_from_upload!(
      family: @family,
      account: @account,
      file: uploaded_file(filename: "Empower_2026-09.pdf", content_type: "application/pdf", content: "%PDF-1.4 Empower Q3")
    )
  end

  test "an upload made while the connection is enabled waits for the sync" do
    assert @statement.paperless_push_pending?

    @connection.update!(enabled: false)
    later = AccountStatement.create_from_upload!(family: @family, account: @account,
                                                 file: uploaded_file(filename: "other.pdf", content_type: "application/pdf", content: "%PDF-1.4 other"))
    assert_nil later.paperless_push_state
  end

  test "uploads, polls the task, links the document and purges the local file" do
    stub_request(:post, paperless_url("/api/documents/post_document/"))
      .to_return(json_response("\"#{TASK_ID}\""))

    sync!

    @statement.reload
    assert @statement.paperless_push_queued?
    assert_equal TASK_ID, @statement.paperless_task_id
    assert @statement.original_file.attached?
    assert_requested(:post, paperless_url("/api/documents/post_document/")) do |request|
      body = request.body.dup.force_encoding("UTF-8")
      body.include?("Robinhood Brokerage Account 2026-09-01 – 2026-09-30") &&
        body.include?(%(name="created"\r\n\r\n2026-09-30)) &&
        body.include?(%(name="document_type"\r\n\r\n21)) &&
        body.include?(%(name="correspondent"\r\n\r\n5)) &&
        body.include?(%(name="tags"\r\n\r\n#{SURE_TAG_ID})) &&
        body.include?(%("#{ACCOUNT_FIELD_ID}":"#{@account.id}"))
    end

    document = paperless_document(id: 301, account: @account, period_start: "2026-07-01", period_end: "2026-09-30", tags: [])
    stub_request(:get, paperless_url("/api/tasks/")).with(query: { "task_id" => TASK_ID })
      .to_return(json_response([ { task_id: TASK_ID, status: "SUCCESS", result: "Success. New document id 301 created", related_document: "301" } ]))
    stub_request(:get, paperless_url("/api/documents/301/")).to_return(json_response(document))
    patch = stub_paperless_document_update(document)
    stub_paperless_documents([ document.merge(tags: [ SURE_TAG_ID ], modified: "2026-10-02T10:00:00Z") ])

    assert_no_difference -> { AccountStatement.count } do
      sync!
    end

    @statement.reload
    assert_equal 301, @statement.paperless_document_id
    assert_nil @statement.paperless_push_state
    assert_not @statement.original_file.attached?
    assert @statement.paperless_hosted?
    assert @statement.manual_upload?
    assert_requested patch
  end

  test "a failed upload keeps the local file and retries next sync" do
    stub_request(:post, paperless_url("/api/documents/post_document/")).to_return(json_response({ detail: "busy" }, status: 503))

    assert_difference -> { DebugLogEntry.where(category: "paperless").count }, 1 do
      sync!
    end

    @statement.reload
    assert @statement.paperless_push_pending?
    assert @statement.original_file.attached?
    assert_includes @statement.paperless_push_error, "503"
  end

  test "a rejected upload stops retrying and keeps the file" do
    stub_request(:post, paperless_url("/api/documents/post_document/")).to_return(json_response({ document: [ "Unsupported" ] }, status: 400))

    sync!

    @statement.reload
    assert @statement.paperless_push_failed?
    assert @statement.original_file.attached?
  end

  test "a duplicate in Paperless links the existing document" do
    @statement.update_columns(paperless_push_state: "queued", paperless_task_id: TASK_ID)
    document = paperless_document(id: 302, tags: [ SURE_TAG_ID ])
    stub_request(:get, paperless_url("/api/tasks/")).with(query: { "task_id" => TASK_ID })
      .to_return(json_response([ { task_id: TASK_ID, status: "FAILURE", result: "Empower.pdf: Not consuming Empower.pdf: It is a duplicate of Empower Q3 (#302).", related_document: nil } ]))
    stub_request(:get, paperless_url("/api/documents/302/")).to_return(json_response(document))
    stub_paperless_document_update(document)

    sync!

    assert_equal 302, @statement.reload.paperless_document_id
    assert_not @statement.original_file.attached?
  end

  private
    def sync!
      result = PaperlessConnection::Syncer.new(@connection.reload).sync
      assert_equal :ok, result.status, result.error&.message
      result
    end
end
