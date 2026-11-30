# frozen_string_literal: true

# Lists API features this server has beyond what its version implies, so a
# client can send a change only when the server takes it. A server without
# this endpoint (404) has none of them.
class Api::V1::CapabilitiesController < Api::V1::BaseController
  FEATURES = %w[
    transaction_activity_label_write
    transaction_category_clear
    transfer_match
    budget_write
    retirement_plan
    retirement_plan_projection
    retirement_projection_methods
  ].freeze

  before_action :ensure_read_scope

  def show
    render_json({ features: FEATURES })
  end
end
