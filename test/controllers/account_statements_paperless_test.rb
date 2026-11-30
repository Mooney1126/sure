# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

# Statements whose file is kept in Paperless, and the statement frequency.
class AccountStatementsPaperlessTest < ActionDispatch::IntegrationTest
  include PaperlessTestHelper

  setup do
    ensure_tailwind_build
    enable_paperless_self_hosting
    sign_in @user = users(:family_admin)
    @family = @user.family
    @account = accounts(:investment)
    @connection = create_paperless_connection(@family)
    @statement = @family.account_statements.create!(
      source: :paperless, paperless_document_id: 401, account: @account, filename: "empower-q3.pdf",
      content_type: "application/pdf", byte_size: 40_000, checksum: "abc", currency: "USD",
      period_start_on: Date.new(2026, 7, 1), period_end_on: Date.new(2026, 9, 30)
    )
  end

  test "streams a Paperless-hosted file through Sure" do
    download = stub_request(:get, paperless_url("/api/documents/401/download/")).with(query: { "original" => "true" }, headers: { "Authorization" => "Token #{PAPERLESS_TOKEN}" })
      .to_return(status: 200, body: "%PDF-1.4 empower", headers: { "Content-Type" => "application/pdf" })

    get file_account_statement_url(@statement, disposition: "attachment")

    assert_response :success
    assert_equal "%PDF-1.4 empower", response.body
    assert_equal "application/pdf", response.media_type
    assert_match(/attachment; filename="empower-q3.pdf"/, response.headers["Content-Disposition"])
    assert_not_includes response.headers.to_h.to_s, PAPERLESS_TOKEN
    assert_requested download
  end

  test "a local file is served from Active Storage" do
    statement = AccountStatement.create_from_upload!(family: @family, account: @account, file: uploaded_file(filename: "local.csv", content_type: "text/csv"))

    get file_account_statement_url(statement)

    assert_response :redirect
    assert_match %r{/rails/active_storage/}, response.location
  end

  test "a document deleted in Paperless is reported, not streamed" do
    stub_request(:get, paperless_url("/api/documents/401/download/")).with(query: hash_including({})).to_return(json_response({ detail: "Not found." }, status: 404))

    get file_account_statement_url(@statement)

    assert_redirected_to account_statement_url(@statement)
    assert @statement.reload.paperless_missing_at.present?
    assert_equal I18n.t("account_statements.file.unavailable"), flash[:alert]
  end

  test "a Paperless outage is reported" do
    stub_request(:get, paperless_url("/api/documents/401/download/")).with(query: hash_including({})).to_timeout

    get file_account_statement_url(@statement)

    assert_redirected_to account_statement_url(@statement)
    assert_equal I18n.t("account_statements.file.paperless_error"), flash[:alert]
  end

  test "statements of other users' private accounts stay hidden" do
    sign_in users(:family_member)
    private_statement = @family.account_statements.create!(
      source: :paperless, paperless_document_id: 402, account: accounts(:other_asset), filename: "x.pdf",
      content_type: "application/pdf", byte_size: 1, checksum: "abc"
    )

    get file_account_statement_url(private_statement)

    assert_response :not_found
  end

  test "the account statements tab links Paperless files and offers the frequency" do
    get account_url(@account, tab: "statements")

    assert_response :success
    assert_select "a[href='#{file_account_statement_path(@statement, disposition: 'inline')}']"
    assert_select "select[name='account[statement_frequency]']"
  end

  test "sets the statement frequency and draws quarters" do
    patch account_statement_frequency_url(@account), params: { account: { statement_frequency: "quarterly" } }

    assert_redirected_to account_url(@account, tab: "statements")
    assert_equal "quarterly", @account.reload.statement_frequency

    get account_url(@account, tab: "statements", statement_year: 2026)
    assert_includes response.body, "Q3 2026"
  end

  test "refuses an unknown statement frequency" do
    patch account_statement_frequency_url(@account), params: { account: { statement_frequency: "weekly" } }

    assert_equal "monthly", @account.reload.statement_frequency
  end
end
