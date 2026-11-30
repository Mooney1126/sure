# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessConnection::ImporterTest < ActiveSupport::TestCase
  include PaperlessTestHelper

  setup do
    enable_paperless_self_hosting
    @family = families(:dylan_family)
    @account = accounts(:investment)
    @connection = create_paperless_connection(@family)
    stub_paperless_schema(options: [ { id: @account.id, label: @account.name } ])
    stub_paperless_options_update
  end

  test "mirrors a document with Period Start and End into a statement" do
    document = paperless_document(id: 101, account: @account, period_start: "2026-07-01", period_end: "2026-09-30", tags: [ SURE_TAG_ID ])
    stub_paperless_documents([ document ])
    stub_paperless_metadata(101, checksum: "9e107d9d372bb6826bd81d3542a419d6", size: 48_000)

    assert_difference -> { @family.account_statements.count }, 1 do
      assert_no_difference -> { ActiveStorage::Blob.count } do
        sync!
      end
    end

    statement = @family.account_statements.find_by!(paperless_document_id: 101)
    assert statement.paperless?
    assert statement.linked?
    assert_equal @account, statement.account
    assert_equal Date.new(2026, 7, 1), statement.period_start_on
    assert_equal Date.new(2026, 9, 30), statement.period_end_on
    assert_equal "empower-101.pdf", statement.filename
    assert_equal 48_000, statement.byte_size
    assert_not statement.original_file.attached?
    assert statement.paperless_hosted?
    assert_equal Time.zone.parse("2026-10-01T10:00:00Z"), statement.paperless_modified_at
    assert_not_requested :patch, paperless_url("/api/documents/101/")
  end

  test "reads the period from the OCR text when the fields are empty and writes it back" do
    text = "Your quarterly statement\nStatement period: July 1, 2026 to September 30, 2026\nOpening balance $1,000.00\nClosing balance $1,200.00"
    document = paperless_document(id: 102, account: @account, content: text, tags: [ OTHER_TAG_ID ],
                                  extra_fields: [ { field: OTHER_FIELD_ID, value: "INV-1" } ])
    stub_paperless_documents([ document ])
    stub_paperless_metadata(102)
    stub_paperless_document_update(document)

    sync!

    statement = @family.account_statements.find_by!(paperless_document_id: 102)
    assert_equal Date.new(2026, 7, 1), statement.period_start_on
    assert_equal Date.new(2026, 9, 30), statement.period_end_on
    assert_includes statement.sanitized_parser_output["metadata_sources"], "paperless_text"

    body = nil
    assert_requested(:patch, paperless_url("/api/documents/102/")) { |request| body = JSON.parse(request.body) }
    fields = body["custom_fields"].to_h { |entry| [ entry["field"], entry["value"] ] }
    assert_equal @account.id, fields[ACCOUNT_FIELD_ID]
    assert_equal "2026-07-01", fields[START_FIELD_ID]
    assert_equal "2026-09-30", fields[END_FIELD_ID]
    assert_equal "INV-1", fields[OTHER_FIELD_ID], "other custom fields are kept"
    assert_equal [ OTHER_TAG_ID, SURE_TAG_ID ], body["tags"], "existing tags are kept and Sure is added"
    assert_equal Time.zone.parse("2026-10-02T10:00:00Z"), statement.reload.paperless_modified_at
  end

  test "re-syncing an unchanged document is idempotent" do
    document = paperless_document(id: 103, account: @account, period_start: "2026-04-01", period_end: "2026-06-30", tags: [ SURE_TAG_ID ])
    stub_paperless_documents([ document ])
    metadata = stub_paperless_metadata(103)

    sync!
    statement = @family.account_statements.find_by!(paperless_document_id: 103)
    updated_at = statement.updated_at

    assert_no_difference -> { @family.account_statements.count } do
      result = sync!
      assert_equal 1, result.import_stats.unchanged
    end

    assert_requested metadata, times: 1
    assert_equal updated_at, statement.reload.updated_at
  end

  test "updates a statement when the document was modified" do
    document = paperless_document(id: 104, account: @account, period_start: "2026-04-01", period_end: "2026-06-30", tags: [ SURE_TAG_ID ])
    stub_paperless_documents([ document ])
    stub_paperless_metadata(104)
    sync!

    other_account = accounts(:depository)
    changed = document.merge(
      modified: "2026-10-05T08:00:00Z",
      custom_fields: [
        { field: ACCOUNT_FIELD_ID, value: other_account.id },
        { field: START_FIELD_ID, value: "2026-01-01" },
        { field: END_FIELD_ID, value: "2026-03-31" }
      ]
    )
    stub_paperless_documents([ changed ])

    result = sync!

    statement = @family.account_statements.find_by!(paperless_document_id: 104)
    assert_equal 1, result.import_stats.updated
    assert_equal other_account, statement.account
    assert_equal Date.new(2026, 1, 1), statement.period_start_on
    assert_equal Date.new(2026, 3, 31), statement.period_end_on
  end

  test "maps documents by option id and skips accounts of other families" do
    stranger = paperless_document(id: 105, account: SecureRandom.uuid, period_start: "2026-01-01", period_end: "2026-03-31")
    unassigned_value = paperless_document(id: 106, account: "not-a-uuid")
    stub_paperless_documents([ stranger, unassigned_value ])

    assert_no_difference -> { AccountStatement.count } do
      result = sync!
      assert_equal 2, result.import_stats.skipped
    end
  end

  test "a cleared Sure Account moves the statement to the inbox" do
    document = paperless_document(id: 107, account: @account, period_start: "2026-01-01", period_end: "2026-03-31", tags: [ SURE_TAG_ID ])
    stub_paperless_documents([ document ])
    stub_paperless_metadata(107)
    sync!

    cleared = document.merge(modified: "2026-10-09T08:00:00Z", custom_fields: [ { field: START_FIELD_ID, value: "2026-01-01" }, { field: END_FIELD_ID, value: "2026-03-31" } ])
    stub_paperless_documents([])
    stub_request(:get, paperless_url("/api/documents/107/")).to_return(json_response(cleared))

    result = sync!

    statement = @family.account_statements.find_by!(paperless_document_id: 107)
    assert_equal 1, result.import_stats.unlinked
    assert_nil statement.account
    assert statement.unmatched?
    assert_nil statement.paperless_missing_at
    assert_includes @family.account_statements.inbox, statement
  end

  test "a document deleted in Paperless keeps its statement, marked missing" do
    document = paperless_document(id: 108, account: @account, period_start: "2026-01-01", period_end: "2026-03-31", tags: [ SURE_TAG_ID ])
    stub_paperless_documents([ document ])
    stub_paperless_metadata(108)
    sync!

    stub_paperless_documents([])
    stub_request(:get, paperless_url("/api/documents/108/")).to_return(json_response({ detail: "Not found." }, status: 404))

    assert_no_difference -> { AccountStatement.count } do
      sync!
    end

    statement = @family.account_statements.find_by!(paperless_document_id: 108)
    assert statement.paperless_missing_at.present?
    assert_equal @account, statement.account
    assert_not statement.file_available?
  end

  test "falls back to reading every document when custom field queries are refused" do
    document = paperless_document(id: 109, account: @account, period_start: "2026-01-01", period_end: "2026-03-31", tags: [ SURE_TAG_ID ])
    unrelated = paperless_document(id: 110, title: "Invoice")
    stub_request(:get, paperless_url("/api/documents/")).with(query: hash_including("custom_field_query" => [ ACCOUNT_FIELD_ID, "exists", true ].to_json))
      .to_return(json_response({ custom_field_query: [ "Invalid" ] }, status: 400))
    stub_request(:get, paperless_url("/api/documents/")).with(query: { "page_size" => "100", "ordering" => "id" })
      .to_return(json_response(paperless_page([ document, unrelated ])))
    stub_paperless_metadata(109)

    sync!

    assert @family.account_statements.exists?(paperless_document_id: 109)
    assert_not @family.account_statements.exists?(paperless_document_id: 110)
  end

  test "links a document to the Sure upload holding the same file" do
    content = "%PDF-1.4 same file"
    statement = AccountStatement.create_from_upload!(family: @family, account: @account, file: uploaded_file(filename: "q3.pdf", content_type: "application/pdf", content: content))
    document = paperless_document(id: 111, account: @account, period_start: "2026-07-01", period_end: "2026-09-30", tags: [ SURE_TAG_ID ])
    stub_paperless_documents([ document ])
    stub_paperless_metadata(111, checksum: Digest::MD5.hexdigest(content))

    assert_no_difference -> { AccountStatement.count } do
      sync!
    end

    statement.reload
    assert_equal 111, statement.paperless_document_id
    assert statement.manual_upload?
    assert_not statement.original_file.attached?
  end

  test "a statement deleted in Sure is not mirrored again until the document changes" do
    document = paperless_document(id: 112, account: @account, period_start: "2026-01-01", period_end: "2026-03-31", tags: [ SURE_TAG_ID ])
    stub_paperless_documents([ document ])
    stub_paperless_metadata(112)
    sync!
    @family.account_statements.find_by!(paperless_document_id: 112).destroy!

    assert_no_difference -> { AccountStatement.count } do
      sync!
    end

    stub_paperless_documents([ document.merge(modified: "2026-11-01T00:00:00Z") ])
    assert_difference -> { AccountStatement.count }, 1 do
      sync!
    end
  end

  private
    def sync!
      result = PaperlessConnection::Syncer.new(@connection.reload).sync
      assert_equal :ok, result.status, result.error&.message
      result
    end
end
