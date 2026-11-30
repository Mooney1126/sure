# frozen_string_literal: true

# Files statements uploaded to Sure in Paperless.
#
# A statement uploaded while the connection is enabled starts as `pending`.
# A sync posts it to Paperless (`queued`, with the consumption task id) and a
# later sync reads the task. Once Paperless names the document, the statement
# is linked to it, its fields and tag are set, and Sure's own copy of the file
# is purged. Until then, and after any failure, the local file stays.
class PaperlessConnection::Uploader
  DUPLICATE_PATTERN = /duplicate.*?#\s*(\d+)/im
  TASK_LOST_AFTER = 2.days

  Stats = Struct.new(:uploaded, :linked, :failed, keyword_init: true)

  attr_reader :connection, :client, :discovery, :stats

  def initialize(connection, client:, discovery:)
    @connection = connection
    @client = client
    @discovery = discovery
    @stats = Stats.new(uploaded: 0, linked: 0, failed: 0)
  end

  def run
    poll_tasks
    upload_pending
    stats
  end

  def poll_tasks
    family.account_statements.paperless_push_queued.where.not(paperless_task_id: nil).find_each do |statement|
      poll(statement)
    end
  end

  def upload_pending
    family.account_statements.paperless_push_pending.with_account.find_each do |statement|
      upload(statement)
    end
  end

  private
    def family
      connection.family
    end

    def upload(statement)
      unless statement.original_file.attached?
        statement.update_columns(paperless_push_state: "failed", paperless_push_error: "No local file to upload")
        return
      end

      task_id = statement.original_file.open do |file|
        post(statement, file)
      end
      statement.update_columns(paperless_push_state: "queued", paperless_task_id: task_id, paperless_push_error: nil, updated_at: Time.current)
      stats.uploaded += 1
    rescue Paperless::Client::ResponseError => e
      fail_push(statement, e, permanent: e.permanent?)
    rescue Paperless::Client::Error, ActiveStorage::FileNotFoundError => e
      fail_push(statement, e, permanent: false)
    end

    def post(statement, file)
      attributes = upload_attributes(statement)
      begin
        client.post_document(io: file, **attributes)
      rescue Paperless::Client::ResponseError => e
        raise unless e.status == 400 && attributes[:custom_fields].present?

        # Paperless versions that refuse field values on upload get them in
        # the PATCH that follows linking instead.
        file.rewind
        client.post_document(io: file, **attributes.merge(custom_fields: nil))
      end
    end

    def upload_attributes(statement)
      account = statement.account
      fields = { discovery.field_ids["account"] => account.id }
      fields[discovery.field_ids["period_start"]] = statement.period_start_on.iso8601 if statement.period_start_on
      fields[discovery.field_ids["period_end"]] = statement.period_end_on.iso8601 if statement.period_end_on

      {
        filename: statement.filename,
        content_type: statement.content_type,
        title: title_for(statement),
        created: statement.period_end_on&.iso8601,
        correspondent: correspondent_id(account),
        document_type: connection.document_type_id(document_type_kind(account)),
        tags: [ discovery.tag_id ].compact,
        custom_fields: fields.reject { |id, _| id.blank? }.transform_keys(&:to_s)
      }
    end

    def poll(statement)
      task = client.task(statement.paperless_task_id)

      if task.nil?
        if statement.updated_at < TASK_LOST_AFTER.ago
          # Paperless no longer knows the task: upload again.
          statement.update_columns(paperless_push_state: "pending", paperless_task_id: nil, paperless_push_error: "Paperless lost the upload task", updated_at: Time.current)
        end
        return
      end

      case task["status"].to_s.upcase
      when "SUCCESS"
        document_id = task["related_document"].presence
        if document_id
          link(statement, document_id.to_i)
        else
          fail_push(statement, "Paperless finished without a document", permanent: true)
        end
      when "FAILURE", "REVOKED"
        result = task["result"].to_s
        if (duplicate_id = result[DUPLICATE_PATTERN, 1])
          link(statement, duplicate_id.to_i)
        else
          fail_push(statement, "Paperless could not consume the file: #{result.truncate(300)}", permanent: true)
        end
      end
    rescue Paperless::Client::Error => e
      statement.update_columns(paperless_push_error: e.message.truncate(500))
    end

    def link(statement, document_id)
      other = family.account_statements.where.not(id: statement.id).find_by(paperless_document_id: document_id)
      if other
        fail_push(statement, "Already in Paperless as another statement", permanent: true)
        return
      end

      document = PaperlessConnection::Document.new(client.document(document_id))
      statement.update!(
        paperless_document_id: document_id,
        paperless_push_state: nil,
        paperless_task_id: nil,
        paperless_push_error: nil,
        paperless_synced_at: Time.current,
        paperless_modified_at: document.modified_at
      )
      write_back(statement, document)
      statement.original_file.purge
      stats.linked += 1
    end

    # Sets what the upload may not have: the account, the period and the tag.
    def write_back(statement, document)
      values = {
        discovery.field_ids["account"] => statement.account_id,
        discovery.field_ids["period_start"] => statement.period_start_on&.iso8601,
        discovery.field_ids["period_end"] => statement.period_end_on&.iso8601
      }.reject { |id, value| id.blank? || value.nil? }
      merged = document.merged_custom_fields(values)
      tag_id = discovery.tag_id
      tags = tag_id && !document.tag_ids.include?(tag_id) ? document.tag_ids + [ tag_id ] : document.tag_ids

      changes = {}
      changes["custom_fields"] = merged if merged != document.custom_fields
      changes["tags"] = tags if tags != document.tag_ids
      return if changes.empty?

      updated = PaperlessConnection::Document.new(client.update_document(document.id, changes))
      statement.update_columns(paperless_modified_at: updated.modified_at) if updated.modified_at
    end

    def fail_push(statement, error, permanent:)
      message = error.is_a?(Exception) ? error.message : error.to_s
      attributes = { paperless_push_error: message.truncate(500), updated_at: Time.current }
      attributes[:paperless_push_state] = "failed" if permanent
      statement.update_columns(attributes)
      stats.failed += 1

      DebugLogEntry.capture(
        category: "paperless",
        level: permanent ? "error" : "warn",
        message: "Paperless upload of a statement failed",
        source: self.class.name,
        provider_key: "paperless",
        family: family,
        account: statement.account,
        metadata: { statement_id: statement.id, permanent: permanent, error: message.truncate(300) }
      )
    end

    def title_for(statement)
      if statement.period_start_on && statement.period_end_on
        "#{statement.account.name} #{statement.period_start_on.iso8601} – #{statement.period_end_on.iso8601}"
      else
        File.basename(statement.filename.to_s, ".*")
      end
    end

    def document_type_kind(account)
      case account.accountable_type
      when "Investment", "Crypto" then "investment"
      when "Depository" then "bank"
      when "CreditCard" then "credit_card"
      end
    end

    # Only an existing correspondent with the institution's exact name;
    # Sure never creates correspondents.
    def correspondent_id(account)
      name = account.institution_name.to_s.strip
      return nil if name.blank?

      @correspondents ||= {}
      return @correspondents[name] if @correspondents.key?(name)

      @correspondents[name] = client.correspondents(name: name).find { |c| c["name"].to_s.casecmp?(name) }&.dig("id")
    rescue Paperless::Client::Error
      @correspondents[name] = nil
    end
end
