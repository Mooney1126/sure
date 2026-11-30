# frozen_string_literal: true

# The Paperless step of a family sync, run after the family's accounts have
# synced. Failures are recorded on the connection, so the job never retries.
class PaperlessSyncJob < ApplicationJob
  queue_as :low_priority

  def perform(family)
    connection = family.paperless_connection
    return unless connection&.active?

    PaperlessConnection::Syncer.new(connection).sync
  end
end
