# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class Paperless::ClientTest < ActiveSupport::TestCase
  include PaperlessTestHelper

  setup do
    @client = Paperless::Client.new(base_url: "#{PAPERLESS_URL}/", token: PAPERLESS_TOKEN)
  end

  test "sends the token and the preferred API version" do
    stub = stub_request(:get, paperless_url("/api/documents/1/"))
      .with(headers: { "Authorization" => "Token #{PAPERLESS_TOKEN}", "Accept" => "application/json; version=9" })
      .to_return(json_response({ id: 1 }))

    assert_equal 1, @client.document(1)["id"]
    assert_requested stub
  end

  test "follows next links on the configured address only" do
    stub_request(:get, paperless_url("/api/tags/")).with(query: { "page_size" => "100" })
      .to_return(json_response(paperless_page([ { id: 1, name: "A" } ], next_url: "https://paperless.example.com/api/tags/?page=2&page_size=100")))
    page_two = stub_request(:get, paperless_url("/api/tags/")).with(query: { "page" => "2", "page_size" => "100" })
      .to_return(json_response(paperless_page([ { id: 2, name: "B" } ])))

    assert_equal [ 1, 2 ], @client.tags.map { |tag| tag["id"] }
    assert_requested page_two
    assert_not_requested :get, %r{paperless\.example\.com}
  end

  test "falls back to the API version the server supports" do
    stub_request(:get, paperless_url("/api/documents/1/"))
      .with(headers: { "Accept" => "application/json; version=9" })
      .to_return(json_response({ detail: "Invalid version in Accept header." }, status: 406, headers: { "X-Api-Version" => "7" }))
    stub_request(:get, paperless_url("/api/documents/1/"))
      .with(headers: { "Accept" => "application/json; version=7" })
      .to_return(json_response({ id: 1 }))

    assert_equal 1, @client.document(1)["id"]
    assert_equal 7, @client.api_version
  end

  test "raises clear errors without the token" do
    stub_request(:get, paperless_url("/api/documents/1/")).to_return(json_response({ detail: "Invalid token." }, status: 401))
    stub_request(:get, paperless_url("/api/documents/2/")).to_return(json_response({ detail: "Not found." }, status: 404))
    stub_request(:get, paperless_url("/api/documents/3/")).to_return(json_response({ detail: "boom" }, status: 500))

    auth = assert_raises(Paperless::Client::AuthenticationError) { @client.document(1) }
    assert_raises(Paperless::Client::NotFoundError) { @client.document(2) }
    server = assert_raises(Paperless::Client::ResponseError) { @client.document(3) }

    assert_equal 500, server.status
    assert_not server.permanent?
    [ auth, server ].each { |error| assert_not_includes error.message, PAPERLESS_TOKEN }
    assert_not_includes @client.inspect, PAPERLESS_TOKEN
  end

  test "turns timeouts and refused connections into connection errors" do
    stub_request(:get, paperless_url("/api/documents/1/")).to_timeout
    stub_request(:get, paperless_url("/api/documents/2/")).to_raise(Errno::ECONNREFUSED)

    timeout = assert_raises(Paperless::Client::ConnectionError) { @client.document(1) }
    assert_raises(Paperless::Client::ConnectionError) { @client.document(2) }
    assert_not_includes timeout.message, PAPERLESS_TOKEN
  end

  test "never writes the token to the log" do
    log = StringIO.new
    logger = ActiveSupport::Logger.new(log)
    stub_request(:get, paperless_url("/api/documents/1/")).to_return(json_response({}, status: 500))

    Rails.stubs(:logger).returns(logger)
    assert_raises(Paperless::Client::ResponseError) { @client.document(1) }

    assert_not_includes log.string, PAPERLESS_TOKEN
  end

  test "uploads a document and returns the task id" do
    stub = stub_request(:post, paperless_url("/api/documents/post_document/"))
      .with(headers: { "Authorization" => "Token #{PAPERLESS_TOKEN}" }) { |request| request.body.include?("Sure statement") && request.body.include?(%("#{ACCOUNT_FIELD_ID}":"abc")) }
      .to_return(json_response("\"0f6c7f3e-6c43-4bd4-9a7b-1d2a2c3b4d5e\""))

    task_id = @client.post_document(io: StringIO.new("%PDF-1.4"), filename: "s.pdf", content_type: "application/pdf",
                                    title: "Sure statement", created: "2026-09-30", tags: [ SURE_TAG_ID ],
                                    custom_fields: { ACCOUNT_FIELD_ID.to_s => "abc" })

    assert_equal "0f6c7f3e-6c43-4bd4-9a7b-1d2a2c3b4d5e", task_id
    assert_requested stub
  end

  test "downloads the original file" do
    stub_request(:get, paperless_url("/api/documents/5/download/")).with(query: { "original" => "true" })
      .to_return(status: 200, body: "%PDF-1.4 file", headers: { "Content-Type" => "application/pdf", "Content-Disposition" => %(attachment; filename="empower.pdf") })

    download = @client.download(5)

    assert_equal "%PDF-1.4 file", download.body
    assert_equal "application/pdf", download.content_type
    assert_equal "empower.pdf", download.filename
  end

  test "requires a token" do
    assert_raises(ArgumentError) { Paperless::Client.new(base_url: PAPERLESS_URL, token: "") }
  end
end
