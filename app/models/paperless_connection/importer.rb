# frozen_string_literal: true

require "digest/md5"

# Mirrors Paperless documents that carry a "Sure Account" into statements of
# that account. The file stays in Paperless: Sure keeps the metadata, the
# period and the balances read from the OCR text.
#
# - A statement is keyed by the Paperless document id; a document is processed
#   again only when its `modified` time changes, so a re-sync is idempotent.
# - Period Start/End, when set, win over the period read from the text.
# - A document whose Sure Account is cleared (or no longer names an account of
#   this family) leaves its statement in the Statement Vault inbox, unlinked.
# - A document deleted in Paperless leaves its statement in place, marked
#   missing, so balances and coverage are not lost silently.
# - Back in Paperless, empty Period Start/End are filled from Sure's period
#   and the "Sure" tag is added, merged with what the document already has.
class PaperlessConnection::Importer
  Stats = Struct.new(:created, :updated, :unchanged, :unlinked, :missing, :skipped, keyword_init: true) do
    def self.empty
      new(created: 0, updated: 0, unchanged: 0, unlinked: 0, missing: 0, skipped: 0)
    end
  end

  attr_reader :connection, :client, :discovery, :stats

  def initialize(connection, client:, discovery:, account_options: [], before_new_document: nil)
    @connection = connection
    @client = client
    @discovery = discovery
    @account_options = account_options
    @before_new_document = before_new_document
    @stats = Stats.empty
  end

  def import
    seen_ids = Set.new
    filtered = true

    begin
      each_document(filtered: true) { |document| seen_ids << document.id; process(document) }
    rescue Paperless::Client::ResponseError => e
      raise unless e.status == 400

      # A Paperless without custom_field_query: read every document instead.
      filtered = false
      each_document(filtered: false) { |document| seen_ids << document.id; process(document) }
    end

    reconcile_unseen(seen_ids, filtered: filtered)
    stats
  end

  private
    def family
      connection.family
    end

    def account_field_id
      discovery.field_ids["account"]
    end

    def each_document(filtered:)
      query = filtered ? [ account_field_id, "exists", true ] : nil
      client.each_document_page(custom_field_query: query) do |page|
        page.each { |attributes| yield PaperlessConnection::Document.new(attributes) }
      end
    end

    def process(document)
      account = account_for(document)
      statement = family.account_statements.find_by(paperless_document_id: document.id)

      if account.nil?
        clear_account(statement, document) if statement
        stats.skipped += 1 unless statement
        return
      end

      if statement.nil?
        return stats.skipped += 1 if connection.ignored_document?(document.id, document.modified_at)

        @before_new_document&.call
        statement = family.account_statements.find_by(paperless_document_id: document.id) || create_or_adopt(document, account)
        return unless statement
      elsif unchanged?(statement, document)
        stats.unchanged += 1
        return
      else
        update_statement(statement, document, account)
        stats.updated += 1
      end

      write_back(statement, document)
    rescue Paperless::Client::NotFoundError
      stats.skipped += 1
    rescue ActiveRecord::RecordInvalid => e
      # One document Sure cannot store must not hold up the others.
      stats.skipped += 1
      DebugLogEntry.capture(
        category: "paperless",
        level: "warn",
        message: "Paperless document could not be mirrored",
        source: self.class.name,
        provider_key: "paperless",
        family: family,
        metadata: { paperless_document_id: document.id, errors: e.record.errors.full_messages.to_sentence.truncate(300) }
      )
    end

    def account_for(document)
      option_id = document.account_option_id(account_field_id, options: @account_options)
      option_id && family.accounts.find_by(id: option_id)
    end

    def unchanged?(statement, document)
      statement.paperless_missing_at.nil? &&
        statement.paperless_modified_at.present? &&
        document.modified_at.present? &&
        statement.paperless_modified_at.to_i == document.modified_at.to_i
    end

    # A document Sure already holds the file of (a statement uploaded here, or
    # the same file uploaded in both places) is linked to that statement
    # instead of becoming a second one.
    def create_or_adopt(document, account)
      metadata = client.document_metadata(document.id)
      checksum = base64_md5(metadata["original_checksum"])

      if checksum && (local = family.account_statements.find_by(paperless_document_id: nil, checksum: checksum))
        adopt(local, document, account)
        stats.updated += 1
        return local
      end

      statement = family.account_statements.build(
        source: :paperless,
        paperless_document_id: document.id,
        account: account,
        review_status: :linked,
        currency: account.currency,
        filename: filename_for(document, metadata),
        content_type: metadata["original_mime_type"].presence&.truncate(100) || "application/pdf",
        byte_size: metadata["original_size"].to_i.positive? ? metadata["original_size"].to_i : 1,
        checksum: checksum || Digest::MD5.base64digest("paperless:#{document.id}"),
        upload_status: :stored
      )
      apply_document(statement, document, detect_text: true)
      statement.save!
      stats.created += 1
      statement
    end

    def adopt(statement, document, account)
      statement.assign_attributes(paperless_document_id: document.id, paperless_push_state: nil, paperless_task_id: nil, paperless_push_error: nil)
      statement.account ||= account
      apply_document(statement, document, detect_text: false)
      statement.save!
      statement.original_file.purge if statement.original_file.attached?
    end

    def update_statement(statement, document, account)
      statement.account = account if statement.account != account
      statement.suggested_account = nil
      statement.review_status = :linked
      statement.currency ||= account.currency
      detect = statement.period_start_on.blank? && statement.sanitized_parser_output.to_h.dig("pdf", "balance_readings").blank?
      apply_document(statement, document, detect_text: detect)
      statement.save!
    end

    def apply_document(statement, document, detect_text:)
      start_on = document.date_value(discovery.field_ids["period_start"])
      end_on = document.date_value(discovery.field_ids["period_end"])
      if start_on && end_on && start_on <= end_on
        statement.period_start_on = start_on
        statement.period_end_on = end_on
      end

      AccountStatement::MetadataDetector.new(statement, content: nil, text: document.content).apply if detect_text && document.content.present?

      statement.paperless_modified_at = document.modified_at
      statement.paperless_synced_at = Time.current
      statement.paperless_missing_at = nil
    end

    def clear_account(statement, document)
      return if unchanged?(statement, document)

      statement.assign_attributes(
        account: nil,
        review_status: :unmatched,
        match_confidence: nil,
        paperless_modified_at: document.modified_at,
        paperless_synced_at: Time.current,
        paperless_missing_at: nil
      )
      statement.assign_account_match
      statement.save!
      stats.unlinked += 1
    end

    # Linked statements whose documents no longer turn up: cleared, or gone.
    def reconcile_unseen(seen_ids, filtered:)
      family.account_statements.in_paperless.where(paperless_missing_at: nil).where.not(paperless_document_id: seen_ids.to_a).find_each do |statement|
        if filtered
          begin
            process(PaperlessConnection::Document.new(client.document(statement.paperless_document_id)))
            next
          rescue Paperless::Client::NotFoundError
            # Deleted in Paperless; marked below.
          end
        end

        statement.update!(paperless_missing_at: Time.current, paperless_synced_at: Time.current)
        stats.missing += 1
      end
    end

    def write_back(statement, document)
      values = {}
      values[discovery.field_ids["period_start"]] = statement.period_start_on&.iso8601
      values[discovery.field_ids["period_end"]] = statement.period_end_on&.iso8601
      values[account_field_id] = statement.account_id if statement.account_id && !document.field_set?(account_field_id)
      merged_fields = document.merged_custom_fields(values.compact)

      tag_id = discovery.tag_id
      tags = tag_id && !document.tag_ids.include?(tag_id) ? document.tag_ids + [ tag_id ] : document.tag_ids

      changes = {}
      changes["custom_fields"] = merged_fields if merged_fields != document.custom_fields
      changes["tags"] = tags if tags != document.tag_ids
      return if changes.empty?

      updated = PaperlessConnection::Document.new(client.update_document(document.id, changes))
      statement.update_columns(paperless_modified_at: updated.modified_at || statement.paperless_modified_at)
    end

    def filename_for(document, metadata)
      name = document.original_file_name || metadata["original_filename"].presence
      name ||= "#{document.title.presence || "paperless-#{document.id}"}.pdf"
      name.to_s.truncate(255, omission: "")
    end

    def base64_md5(hex)
      return nil unless hex.to_s.match?(/\A\h{32}\z/)

      [ [ hex ].pack("H*") ].pack("m0")
    end
end
