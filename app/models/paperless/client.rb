# frozen_string_literal: true

require "faraday/multipart"

# A small client for the Paperless-ngx REST API.
#
# The token travels only in the Authorization header. No request logger is
# attached and error messages carry the request path and status, never headers
# or URLs with credentials, so the token cannot end up in a log line.
class Paperless::Client
  Error = Class.new(StandardError)
  ConnectionError = Class.new(Error)
  AuthenticationError = Class.new(Error)
  NotFoundError = Class.new(Error)
  class ResponseError < Error
    attr_reader :status

    def initialize(message, status:)
      @status = status
      super(message)
    end

    # A 4xx other than auth/rate limiting: the request itself is wrong and
    # sending it again will not help.
    def permanent?
      status.to_i.between?(400, 499) && ![ 401, 403, 408, 429 ].include?(status.to_i)
    end
  end
  TooLargeError = Class.new(Error)

  Download = Data.define(:body, :content_type, :filename)

  PREFERRED_API_VERSION = 9
  OPEN_TIMEOUT = 5
  READ_TIMEOUT = 30
  UPLOAD_TIMEOUT = 120
  PAGE_SIZE = 100
  MAX_PAGES = 500
  MAX_DOWNLOAD_SIZE = 100.megabytes

  TRANSPORT_ERRORS = [
    Faraday::ConnectionFailed,
    Faraday::TimeoutError,
    Faraday::SSLError,
    Timeout::Error,
    SocketError,
    EOFError,
    IOError,
    SystemCallError,
    OpenSSL::SSL::SSLError
  ].freeze

  attr_reader :base_url, :api_version

  def initialize(base_url:, token:, api_version: nil)
    @base_url = base_url.to_s.strip.chomp("/")
    @token = token.to_s
    @api_version = (api_version.presence || PREFERRED_API_VERSION).to_i
    raise ArgumentError, "Paperless API token is missing" if @token.blank?
    raise ArgumentError, "Paperless address is missing" if @base_url.blank?
  end

  def inspect
    "#<#{self.class.name} base_url=#{base_url.inspect} api_version=#{api_version}>"
  end

  # --- Resources -----------------------------------------------------------

  def custom_fields
    all_pages("/api/custom_fields/")
  end

  def tags(name: nil)
    all_pages("/api/tags/", name.present? ? { name__iexact: name } : {})
  end

  def document_types
    all_pages("/api/document_types/")
  end

  def correspondent(id)
    request(:get, "/api/correspondents/#{Integer(id)}/")
  end

  def correspondents(name:)
    all_pages("/api/correspondents/", name__iexact: name)
  end

  def create_custom_field(name:, data_type:, extra_data: nil)
    body = { name: name, data_type: data_type }
    body[:extra_data] = extra_data if extra_data
    request(:post, "/api/custom_fields/", body: body)
  end

  def update_custom_field(id, attributes)
    request(:patch, "/api/custom_fields/#{Integer(id)}/", body: attributes)
  end

  def create_tag(name:)
    request(:post, "/api/tags/", body: { name: name, matching_algorithm: 0 })
  end

  # Yields every page of documents. `custom_field_query` is a Paperless
  # query atom such as [12, "exists", true].
  def each_document_page(custom_field_query: nil, &block)
    params = { page_size: PAGE_SIZE, ordering: "id" }
    params[:custom_field_query] = custom_field_query.to_json if custom_field_query
    each_page("/api/documents/", params, &block)
  end

  def document(id)
    request(:get, "/api/documents/#{Integer(id)}/")
  end

  def document_metadata(id)
    request(:get, "/api/documents/#{Integer(id)}/metadata/")
  end

  def update_document(id, attributes)
    request(:patch, "/api/documents/#{Integer(id)}/", body: attributes)
  end

  # Returns the original file. Stops reading once MAX_DOWNLOAD_SIZE is passed.
  def download(id)
    path = "/api/documents/#{Integer(id)}/download/"
    body = +"".b
    response = perform(path) do
      connection.get(path, { original: true }) do |req|
        req.options.on_data = proc do |chunk, _received|
          body << chunk
          raise TooLargeError, "Paperless document is larger than #{MAX_DOWNLOAD_SIZE / 1.megabyte}MB" if body.bytesize > MAX_DOWNLOAD_SIZE
        end
      end
    end
    check_response!(response, path)

    body = response.body.to_s.b if body.empty? && response.body.present?
    Download.new(
      body: body,
      content_type: response.headers["content-type"].to_s.split(";").first.presence,
      filename: filename_from_disposition(response.headers["content-disposition"])
    )
  end

  # Uploads a file for consumption. Paperless answers with the id of the
  # consumption task; the document id is known once the task has finished.
  def post_document(io:, filename:, content_type:, title: nil, created: nil, correspondent: nil,
                    document_type: nil, tags: [], custom_fields: nil)
    payload = {
      document: Faraday::Multipart::FilePart.new(io, content_type, filename)
    }
    payload[:title] = title if title.present?
    payload[:created] = created.to_s if created.present?
    payload[:correspondent] = correspondent.to_s if correspondent.present?
    payload[:document_type] = document_type.to_s if document_type.present?
    # One tag is all Sure sets; a repeated key would need a custom encoder.
    payload[:tags] = Array(tags).first.to_s if Array(tags).any?
    payload[:custom_fields] = custom_fields.to_json if custom_fields.present?

    path = "/api/documents/post_document/"
    response = perform(path) do
      upload_connection.post(path, payload)
    end
    check_response!(response, path)

    task_id = parse_json(response.body, path)
    task_id = task_id["task_id"] if task_id.is_a?(Hash)
    raise Error, "Paperless did not return a task id" unless task_id.is_a?(String) && task_id.present?

    task_id
  end

  def task(task_id)
    Array(request(:get, "/api/tasks/", params: { task_id: task_id })).first
  end

  # --- Plumbing -------------------------------------------------------------

  def request(method, path, params: {}, body: nil, negotiated: false)
    response = perform(path) do
      connection.run_request(method, path, body&.to_json, json_headers) do |req|
        req.params.update(params) if params.present?
      end
    end

    if response.status == 406 && !negotiated && (version = negotiate_version(response))
      @api_version = version
      return request(method, path, params: params, body: body, negotiated: true)
    end

    check_response!(response, path)
    parse_json(response.body, path)
  end

  private
    attr_reader :token

    def each_page(path, params = {})
      next_path = path
      next_params = params
      MAX_PAGES.times do
        page = request(:get, next_path, params: next_params)
        yield Array(page["results"])

        next_url = page["next"]
        return if next_url.blank?

        next_path, next_params = relative_page(next_url)
      end

      raise Error, "Paperless returned more than #{MAX_PAGES} pages for #{path}"
    end

    def all_pages(path, params = {})
      results = []
      each_page(path, { page_size: PAGE_SIZE }.merge(params)) { |page| results.concat(page) }
      results
    end

    # Paperless builds `next` from its own idea of its host name, which may
    # differ from the address Sure uses. Only the path and query are kept, so
    # the request (and its token) always goes to the configured address.
    def relative_page(url)
      uri = URI.parse(url)
      [ uri.path, Rack::Utils.parse_query(uri.query) ]
    rescue URI::InvalidURIError
      raise Error, "Paperless returned an invalid next page link"
    end

    def negotiate_version(response)
      supported = response.headers["x-api-version"].to_i
      return nil unless supported.positive? && supported < api_version

      supported
    end

    def perform(path)
      yield
    rescue TooLargeError
      raise
    rescue *TRANSPORT_ERRORS => e
      raise ConnectionError, "Paperless is unreachable (#{e.class.name.demodulize}) for #{path}"
    end

    def check_response!(response, path)
      case response.status
      when 200..299
        response
      when 401, 403
        raise AuthenticationError, "Paperless rejected the API token (HTTP #{response.status}) for #{path}"
      when 404
        raise NotFoundError, "Paperless returned not found for #{path}"
      else
        raise ResponseError.new("Paperless returned HTTP #{response.status} for #{path}#{error_detail(response)}", status: response.status)
      end
    end

    # A short, credential-free hint from a JSON error body.
    def error_detail(response)
      parsed = JSON.parse(response.body.to_s)
      detail = parsed.is_a?(Hash) ? (parsed["detail"] || parsed.values.flatten.first) : parsed
      detail.present? ? ": #{detail.to_s.truncate(200)}" : ""
    rescue JSON::ParserError, TypeError
      ""
    end

    def parse_json(body, path)
      return nil if body.blank?

      JSON.parse(body)
    rescue JSON::ParserError
      raise Error, "Paperless returned a response that is not JSON for #{path}"
    end

    def filename_from_disposition(header)
      return nil if header.blank?

      if (encoded = header[/filename\*=(?:UTF-8'')?([^;]+)/i, 1])
        CGI.unescape(encoded.delete('"'))
      else
        header[/filename="?([^";]+)"?/i, 1]
      end
    end

    def json_headers
      { "Content-Type" => "application/json" }
    end

    def default_headers
      {
        "Authorization" => "Token #{token}",
        "Accept" => "application/json; version=#{api_version}",
        "User-Agent" => "Sure"
      }
    end

    def connection
      Faraday.new(url: base_url, headers: default_headers, request: { open_timeout: OPEN_TIMEOUT, timeout: READ_TIMEOUT })
    end

    def upload_connection
      Faraday.new(url: base_url, headers: default_headers, request: { open_timeout: OPEN_TIMEOUT, timeout: UPLOAD_TIMEOUT }) do |f|
        f.request :multipart
        f.request :url_encoded
      end
    end
end
