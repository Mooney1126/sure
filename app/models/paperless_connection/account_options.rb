# frozen_string_literal: true

# Keeps one "Sure Account" option per family account: its id is the account
# UUID, its label the account name. Labels follow renames; options are never
# removed, so documents filed under a closed or deleted account keep their
# value.
class PaperlessConnection::AccountOptions
  attr_reader :connection, :client

  def initialize(connection, client:)
    @connection = connection
    @client = client
  end

  # Returns the select options as they stand in Paperless after the update.
  def sync(account_field)
    return [] if account_field.blank?

    extra_data = account_field["extra_data"].to_h
    options = Array(extra_data["select_options"])
    # Plain-string options (Paperless before 2.13) have no ids to map.
    return options unless options.all? { |option| option.is_a?(Hash) }

    desired = desired_labels
    updated = options.map do |option|
      label = desired.delete(option["id"].to_s.downcase)
      label && option["label"] != label ? option.merge("label" => label) : option
    end
    desired.each { |id, label| updated << { "id" => id, "label" => label } }

    return options if updated == options

    client.update_custom_field(account_field["id"], extra_data: extra_data.merge("select_options" => updated))
    updated
  end

  def label_for(account)
    label = account.name.to_s.strip
    institution = account.institution_name.to_s.strip
    label = "#{label} (#{institution})" if institution.present? && !label.downcase.include?(institution.downcase)
    label = "#{label} #{I18n.t('paperless_connection.closed_suffix', locale: I18n.default_locale)}" if account.disabled?
    label.truncate(128)
  end

  private
    def desired_labels
      connection.family.accounts.where(status: %w[active disabled]).order(:created_at).to_h do |account|
        [ account.id.to_s.downcase, label_for(account) ]
      end
    end
end
