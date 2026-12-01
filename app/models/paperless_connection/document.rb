# frozen_string_literal: true

# A Paperless document as the API returns it, with the custom field and tag
# handling Sure needs. PATCHing custom_fields or tags replaces the whole list,
# so every change starts from the document's current values.
class PaperlessConnection::Document
  UUID_PATTERN = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

  attr_reader :attributes

  def initialize(attributes)
    @attributes = attributes.to_h
  end

  def id
    attributes["id"]
  end

  def title
    attributes["title"].to_s
  end

  def content
    attributes["content"].to_s
  end

  def original_file_name
    attributes["original_file_name"].presence
  end

  def modified_at
    Time.zone.parse(attributes["modified"].to_s) if attributes["modified"].present?
  rescue ArgumentError
    nil
  end

  def correspondent_id
    attributes["correspondent"].presence&.to_i
  end

  def tag_ids
    Array(attributes["tags"]).map(&:to_i)
  end

  def custom_fields
    Array(attributes["custom_fields"]).map { |entry| { "field" => entry["field"].to_i, "value" => entry["value"] } }
  end

  def field_value(field_id)
    return nil if field_id.blank?

    custom_fields.find { |entry| entry["field"] == field_id.to_i }&.dig("value")
  end

  def field_set?(field_id)
    field_value(field_id).present?
  end

  def date_value(field_id)
    value = field_value(field_id)
    Date.iso8601(value.to_s) if value.present?
  rescue Date::Error
    nil
  end

  MONETARY_PATTERN = /\A(?<currency>[A-Za-z]{3})?\s*(?<amount>-?\d+(?:\.\d+)?)\z/

  # A Paperless monetary value ("USD1234.50", or "1234.50" in the field's
  # default currency) as [amount, currency or nil].
  def monetary_value(field_id)
    value = field_value(field_id)
    match = value.to_s.strip.match(MONETARY_PATTERN) if value.present?
    return nil unless match

    [ BigDecimal(match[:amount]), match[:currency]&.upcase ]
  end

  # The account UUID chosen in the select field. Older Paperless versions
  # store the option's position instead of its id.
  def account_option_id(field_id, options: [])
    value = field_value(field_id)
    value = options[value]&.then { |option| option.is_a?(Hash) ? option["id"] : nil } if value.is_a?(Integer)
    value = value.to_s
    value.match?(UUID_PATTERN) ? value.downcase : nil
  end

  # Custom field list with `values` merged in; fields already set win unless
  # `overwrite` lists them.
  def merged_custom_fields(values, overwrite: [])
    merged = custom_fields
    values.each do |field_id, value|
      next if field_id.blank? || value.nil?

      existing = merged.find { |entry| entry["field"] == field_id.to_i }
      if existing.nil?
        merged << { "field" => field_id.to_i, "value" => value }
      elsif existing["value"].blank? || overwrite.include?(field_id)
        existing["value"] = value
      end
    end
    merged
  end
end
