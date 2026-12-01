# frozen_string_literal: true

# Finds the custom fields, tag and document types Sure works with in Paperless
# by name and caches their ids on the connection. Ids are never assumed: they
# differ between installations.
class PaperlessConnection::Discovery
  FIELDS = {
    "account" => { name: PaperlessConnection::ACCOUNT_FIELD_NAME, data_type: "select" },
    "period_start" => { name: PaperlessConnection::PERIOD_START_FIELD_NAME, data_type: "date" },
    "period_end" => { name: PaperlessConnection::PERIOD_END_FIELD_NAME, data_type: "date" }
  }.freeze
  # Used when present with the right type; never reported missing or created.
  OPTIONAL_FIELDS = {
    "opening_balance" => { name: PaperlessConnection::OPENING_BALANCE_FIELD_NAME, data_type: "monetary" },
    "closing_balance" => { name: PaperlessConnection::CLOSING_BALANCE_FIELD_NAME, data_type: "monetary" }
  }.freeze

  Result = Data.define(:field_ids, :account_field, :tag_id, :document_type_ids, :missing_fields, :invalid_fields, :missing_tag, :api_version) do
    def complete?
      missing_fields.empty? && invalid_fields.empty? && !missing_tag
    end

    def missing_names
      names = missing_fields.map { |key| FIELDS.fetch(key)[:name] }
      names << PaperlessConnection::TAG_NAME if missing_tag
      names
    end

    def invalid_names
      invalid_fields.map { |key| FIELDS.fetch(key)[:name] }
    end
  end

  attr_reader :connection

  def initialize(connection, client: nil)
    @connection = connection
    @client = client
  end

  def run
    fields = client.custom_fields
    by_name = fields.index_by { |field| field["name"].to_s.strip.downcase }

    field_ids = {}
    missing = []
    invalid = []
    FIELDS.each do |key, spec|
      field = by_name[spec[:name].downcase]
      if field.nil?
        missing << key
      elsif field["data_type"] != spec[:data_type]
        invalid << key
      else
        field_ids[key] = field["id"]
      end
    end

    OPTIONAL_FIELDS.each do |key, spec|
      field = by_name[spec[:name].downcase]
      field_ids[key] = field["id"] if field && field["data_type"] == spec[:data_type]
    end

    tag = client.tags(name: PaperlessConnection::TAG_NAME).find { |t| t["name"].to_s.casecmp?(PaperlessConnection::TAG_NAME) }
    types = client.document_types.index_by { |type| type["name"].to_s.strip.downcase }
    type_ids = PaperlessConnection::DOCUMENT_TYPE_NAMES.to_h { |kind, name| [ kind, types[name.downcase]&.dig("id") ] }.compact

    result = Result.new(
      field_ids: field_ids,
      account_field: field_ids["account"] && by_name[FIELDS["account"][:name].downcase],
      tag_id: tag&.dig("id"),
      document_type_ids: type_ids,
      missing_fields: missing,
      invalid_fields: invalid,
      missing_tag: tag.nil?,
      api_version: client.api_version
    )
    remember(result)
    result
  end

  # Creates whatever is missing. Only ever called from an explicit request.
  def create_missing!
    result = run
    result.missing_fields.each do |key|
      spec = FIELDS.fetch(key)
      extra_data = spec[:data_type] == "select" ? { select_options: [], default_currency: nil } : nil
      client.create_custom_field(name: spec[:name], data_type: spec[:data_type], extra_data: extra_data)
    end
    client.create_tag(name: PaperlessConnection::TAG_NAME) if result.missing_tag
    run
  end

  private
    def client
      @client ||= connection.client
    end

    def remember(result)
      return unless connection.persisted?

      connection.update_columns(
        metadata: connection.metadata.merge(
          "custom_fields" => result.field_ids,
          "tag_id" => result.tag_id,
          "document_types" => result.document_type_ids,
          "api_version" => result.api_version,
          "checked_at" => Time.current.iso8601
        ),
        updated_at: Time.current
      )
    end
end
