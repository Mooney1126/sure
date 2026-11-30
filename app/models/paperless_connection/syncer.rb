# frozen_string_literal: true

# One Paperless pass of the family sync: discover the fields, keep the Sure
# Account options current, file Sure uploads in Paperless, then mirror
# Paperless documents into statements. Any failure is recorded on the
# connection and in the debug log and is retried by the next sync; it never
# fails the family sync.
class PaperlessConnection::Syncer
  Result = Data.define(:status, :import_stats, :upload_stats, :error)

  attr_reader :connection

  def initialize(connection)
    @connection = connection
  end

  def sync
    return Result.new(status: :skipped, import_stats: nil, upload_stats: nil, error: nil) unless connection.active?
    return Result.new(status: :busy, import_stats: nil, upload_stats: nil, error: nil) unless connection.claim_sync!

    begin
      perform
    ensure
      connection.release_sync!
    end
  end

  private
    def perform
      client = connection.client
      discovery = PaperlessConnection::Discovery.new(connection, client: client).run
      unless discovery.complete?
        raise Paperless::Client::Error, I18n.t(
          "paperless_connection.errors.setup_incomplete",
          names: (discovery.missing_names + discovery.invalid_names).to_sentence
        )
      end

      options = PaperlessConnection::AccountOptions.new(connection, client: client).sync(discovery.account_field)
      uploader = PaperlessConnection::Uploader.new(connection, client: client, discovery: discovery)
      uploader.poll_tasks

      polled_again = false
      importer = PaperlessConnection::Importer.new(
        connection,
        client: client,
        discovery: discovery,
        account_options: options,
        # An upload may have finished since the poll above; link it first so
        # its document does not come in as a second statement.
        before_new_document: -> { polled_again ||= (uploader.poll_tasks || true) }
      )
      import_stats = importer.import
      uploader.upload_pending

      connection.record_success!
      Result.new(status: :ok, import_stats: import_stats, upload_stats: uploader.stats, error: nil)
    rescue StandardError => e
      record_failure(e)
      Rails.error.report(e, handled: true, context: { paperless_connection_id: connection.id }) unless e.is_a?(Paperless::Client::Error)
      Result.new(status: :failed, import_stats: nil, upload_stats: nil, error: e)
    end

    def record_failure(error)
      connection.record_failure!(error)
      DebugLogEntry.capture(
        category: "paperless",
        level: "error",
        message: "Paperless sync failed",
        source: self.class.name,
        provider_key: "paperless",
        family: connection.family,
        metadata: { error_class: error.class.name, error: error.message.truncate(500) }
      )
    end
end
