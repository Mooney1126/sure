# frozen_string_literal: true

# WebMock stand-ins for the Paperless-ngx API, shaped like its responses.
module PaperlessTestHelper
  PAPERLESS_URL = "http://paperless.test:8000"
  PAPERLESS_TOKEN = "paperless-test-token-0123456789"
  ACCOUNT_FIELD_ID = 11
  START_FIELD_ID = 12
  END_FIELD_ID = 13
  OTHER_FIELD_ID = 14
  OPENING_FIELD_ID = 15
  CLOSING_FIELD_ID = 16
  CORRESPONDENT_ID = 5
  SURE_TAG_ID = 7
  OTHER_TAG_ID = 3
  DOCUMENT_TYPES = { "Investment Statement" => 21, "Bank Statement" => 22, "Credit Card Statement" => 23 }.freeze

  def enable_paperless_self_hosting
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
  end

  def create_paperless_connection(family, **attributes)
    family.create_paperless_connection!(
      { base_url: PAPERLESS_URL, api_token: PAPERLESS_TOKEN, enabled: true }.merge(attributes)
    )
  end

  def paperless_url(path)
    "#{PAPERLESS_URL}#{path}"
  end

  def paperless_page(results, next_url: nil)
    { count: results.size, next: next_url, previous: nil, all: results.map { |r| r[:id] || r["id"] }, results: results }.to_json
  end

  def json_response(body, status: 200, headers: {})
    { status: status, body: body.is_a?(String) ? body : body.to_json, headers: { "Content-Type" => "application/json", "X-Api-Version" => "9" }.merge(headers) }
  end

  def account_field_json(options)
    {
      id: ACCOUNT_FIELD_ID,
      name: "Sure Account",
      data_type: "select",
      extra_data: { select_options: options, default_currency: nil },
      document_count: 0
    }
  end

  def stub_paperless_schema(options: [], missing: [], tag: true, balance_fields: false, correspondent: "Empower")
    fields = [
      account_field_json(options),
      { id: START_FIELD_ID, name: "Period Start", data_type: "date", extra_data: {} },
      { id: END_FIELD_ID, name: "Period End", data_type: "date", extra_data: {} },
      { id: OTHER_FIELD_ID, name: "Invoice Number", data_type: "string", extra_data: {} }
    ]
    if balance_fields
      fields << { id: OPENING_FIELD_ID, name: "Opening Balance", data_type: "monetary", extra_data: { default_currency: "USD" } }
      fields << { id: CLOSING_FIELD_ID, name: "Closing Balance", data_type: balance_fields == :wrong_type ? "string" : "monetary", extra_data: { default_currency: "USD" } }
    end
    fields = fields.reject { |field| missing.include?(field[:name]) }

    stub_request(:get, paperless_url("/api/correspondents/#{CORRESPONDENT_ID}/"))
      .to_return(json_response({ id: CORRESPONDENT_ID, name: correspondent }))

    stub_request(:get, paperless_url("/api/custom_fields/")).with(query: hash_including({}))
      .to_return(json_response(paperless_page(fields)))
    stub_request(:get, paperless_url("/api/tags/")).with(query: hash_including({}))
      .to_return(json_response(paperless_page(tag ? [ { id: SURE_TAG_ID, name: "Sure" } ] : [])))
    stub_request(:get, paperless_url("/api/document_types/")).with(query: hash_including({}))
      .to_return(json_response(paperless_page(DOCUMENT_TYPES.map { |name, id| { id: id, name: name } })))
  end

  def stub_paperless_options_update
    stub_request(:patch, paperless_url("/api/custom_fields/#{ACCOUNT_FIELD_ID}/"))
      .to_return { |request| json_response(account_field_json(JSON.parse(request.body).dig("extra_data", "select_options"))) }
  end

  def paperless_document(id:, account: nil, period_start: nil, period_end: nil, modified: "2026-10-01T10:00:00Z",
                         content: "", tags: [], extra_fields: [], title: nil)
    custom_fields = []
    custom_fields << { field: ACCOUNT_FIELD_ID, value: account.is_a?(Account) ? account.id : account } if account
    custom_fields << { field: START_FIELD_ID, value: period_start } if period_start
    custom_fields << { field: END_FIELD_ID, value: period_end } if period_end
    custom_fields.concat(extra_fields)

    {
      id: id,
      title: title || "Empower statement #{id}",
      created: period_end || "2026-09-30",
      modified: modified,
      correspondent: CORRESPONDENT_ID,
      document_type: 21,
      tags: tags,
      custom_fields: custom_fields,
      content: content,
      original_file_name: "empower-#{id}.pdf"
    }
  end

  def stub_paperless_documents(documents, filtered: true)
    stub = stub_request(:get, paperless_url("/api/documents/"))
    stub = filtered ? stub.with(query: hash_including("custom_field_query" => [ ACCOUNT_FIELD_ID, "exists", true ].to_json)) : stub.with(query: hash_including({}))
    stub.to_return(json_response(paperless_page(documents)))
  end

  def stub_paperless_metadata(id, checksum: "0" * 32, size: 12_345, mime: "application/pdf")
    stub_request(:get, paperless_url("/api/documents/#{id}/metadata/"))
      .to_return(json_response({ original_checksum: checksum, original_size: size, original_mime_type: mime, original_filename: "empower-#{id}.pdf", has_archive_version: true }))
  end

  # PATCH answers with the merged document and a later `modified`.
  def stub_paperless_document_update(document, modified: "2026-10-02T10:00:00Z")
    stub_request(:patch, paperless_url("/api/documents/#{document[:id]}/"))
      .to_return { |request| json_response(document.merge(JSON.parse(request.body).symbolize_keys).merge(modified: modified)) }
  end
end
