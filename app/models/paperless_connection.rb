# frozen_string_literal: true

# A family's link to a Paperless-ngx instance. Statements filed in Paperless
# with a "Sure Account" are mirrored into Sure, and statements uploaded to Sure
# are filed in Paperless, as part of the family sync.
class PaperlessConnection < ApplicationRecord
  include Encryptable

  DEFAULT_BASE_URL = "http://paperless-ngx:8000"
  ACCOUNT_FIELD_NAME = "Sure Account"
  PERIOD_START_FIELD_NAME = "Period Start"
  PERIOD_END_FIELD_NAME = "Period End"
  # Optional money fields, filled in Paperless by hand or by a tool such as
  # paperless-gpt. Sure reads them when they exist and are of type monetary.
  OPENING_BALANCE_FIELD_NAME = "Opening Balance"
  CLOSING_BALANCE_FIELD_NAME = "Closing Balance"
  TAG_NAME = "Sure"
  DOCUMENT_TYPE_NAMES = {
    "investment" => "Investment Statement",
    "bank" => "Bank Statement",
    "credit_card" => "Credit Card Statement"
  }.freeze
  SYNC_CLAIM_TTL = 30.minutes
  # Cloud metadata endpoints are never a Paperless server.
  BLOCKED_HOSTS = %w[169.254.169.254 metadata.google.internal metadata fd00:ec2::254].freeze

  if encryption_ready?
    encrypts :api_token
  end

  belongs_to :family

  validates :base_url, presence: true, length: { maximum: 255 }
  validate :base_url_is_http

  before_validation :normalize_base_url

  scope :active, -> { where(enabled: true).where.not(api_token: [ nil, "" ]) }

  class << self
    # Paperless is reached on the operator's own network, so it is offered only
    # where the operator also runs Sure.
    def available?
      Rails.configuration.app_mode.self_hosted?
    end
  end

  def configured?
    api_token.present? && base_url.present?
  end

  def active?
    self.class.available? && enabled? && configured?
  end

  def client
    Paperless::Client.new(base_url: base_url, token: api_token, api_version: metadata["api_version"])
  end

  def discovery
    Discovery.new(self)
  end

  def field_id(key)
    metadata.dig("custom_fields", key.to_s)
  end

  def tag_id
    metadata["tag_id"]
  end

  def document_type_id(kind)
    metadata.dig("document_types", kind.to_s)
  end

  def document_url(document_id)
    return nil if document_id.blank? || base_url.blank?

    "#{base_url}/documents/#{document_id}/details"
  end

  # A Paperless document deleted from Sure is not mirrored again unless it
  # changes in Paperless afterwards.
  def ignore_document!(document_id, modified_at)
    with_lock do
      ignored = metadata.fetch("ignored_documents", {}).merge(document_id.to_s => modified_at&.iso8601)
      update!(metadata: metadata.merge("ignored_documents" => ignored))
    end
  end

  def ignored_document?(document_id, modified_at)
    ignored_at = metadata.dig("ignored_documents", document_id.to_s)
    return false unless metadata.fetch("ignored_documents", {}).key?(document_id.to_s)
    return true if ignored_at.blank? || modified_at.blank?

    modified_at <= Time.zone.parse(ignored_at)
  end

  def record_success!
    update_columns(last_synced_at: Time.current, last_error: nil, last_error_at: nil, updated_at: Time.current)
  end

  def record_failure!(error)
    message = error.is_a?(Exception) ? error.message : error.to_s
    update_columns(last_error: message.truncate(1000), last_error_at: Time.current, updated_at: Time.current)
  end

  # Atomically claims the connection for one sync; false while another holds it.
  def claim_sync!
    claimed = self.class.where(id: id)
      .where("sync_started_at IS NULL OR sync_started_at < ?", SYNC_CLAIM_TTL.ago)
      .update_all(sync_started_at: Time.current)
    claimed == 1
  end

  def release_sync!
    update_columns(sync_started_at: nil)
  end

  def masked_token
    api_token.present? ? "********" : ""
  end

  private
    def normalize_base_url
      self.base_url = base_url.to_s.strip.chomp("/").presence || DEFAULT_BASE_URL
    end

    def base_url_is_http
      uri = URI.parse(base_url.to_s)
      unless uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.blank? && uri.query.blank? && uri.fragment.blank?
        errors.add(:base_url, :invalid)
        return
      end

      errors.add(:base_url, :invalid) if BLOCKED_HOSTS.include?(uri.host.downcase.delete("[]")) || uri.host.start_with?("169.254.")
    rescue URI::InvalidURIError
      errors.add(:base_url, :invalid)
    end
end
