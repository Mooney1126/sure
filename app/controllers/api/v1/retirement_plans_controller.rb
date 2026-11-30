# frozen_string_literal: true

# The caller's own retirement plan. Plans are per user, so there is no id:
# the plan is always the authenticated user's, and another user's plan cannot
# be named.
class Api::V1::RetirementPlansController < Api::V1::BaseController
  include Api::V1::RetirementPlanApi

  # The payload's keys are checked strictly, so nothing is wrapped for us.
  wrap_parameters false

  CLIENT_SETTINGS_KEYS = %w[schema_version settings].freeze

  before_action :ensure_read_scope, only: %i[show projection]
  before_action :ensure_write_scope, :reject_guest_writes!, only: %i[update funding_accounts]

  def show
    editor
    render :show
  end

  # Sets plan columns and merges client settings in one change, guarded by
  # the lock version the client last read. Creates the plan on first change.
  def update
    plan_params = object_param(params, :retirement_plan, required: true)
    lock_version = integer_param(params.fetch(:lock_version) { raise InvalidParamError, "lock_version is required" }, "lock_version")
    client_settings = object_param(plan_params, "client_settings")
    attributes = scalar_attributes(plan_params.except("client_settings"), RetirementPlan::Editor::PLAN_ATTRIBUTES, "retirement plan")
    date_attribute!(attributes, "retirement_date")

    editor.update!(lock_version: lock_version, attributes: attributes, **client_settings_changes(client_settings))
    render :show
  rescue RetirementPlan::Editor::StaleLockVersion
    @editor = RetirementPlan::Editor.new(current_resource_owner)
    render :conflict, status: :conflict
  end

  # Replaces the accounts that fund the plan; an empty list returns to the
  # default set (the user's cash, investment and crypto accounts).
  def funding_accounts
    ids = params.fetch(:account_ids) { raise InvalidParamError, "account_ids is required" }
    unless ids.is_a?(Array) && ids.all? { |id| id.is_a?(String) && valid_uuid?(id) }
      raise InvalidParamError, "account_ids must be an array of account ids"
    end

    editor.replace_funding_accounts!(ids.map(&:downcase))
    render :show
  end

  # The planner's own figures for today, computed on request.
  def projection
    @report = RetirementPlan::Report.new(editor.plan, as_of: Date.current)
    extras = params[:include].to_s.split(",").map(&:strip)
    @monte_carlo = @report.monte_carlo(confident_year: extras.include?("confident_year"), heatmap: extras.include?("heatmap"))
    @outlook = @report.outlook
    render :projection
  end

  private

    def client_settings_changes(client_settings)
      unknown = client_settings.keys - CLIENT_SETTINGS_KEYS
      raise InvalidParamError, "Unknown client_settings keys: #{unknown.join(', ')}" if unknown.any?

      settings = client_settings.fetch("settings", {})
      raise InvalidParamError, "client_settings.settings must be an object" unless settings.is_a?(Hash)

      schema_version = client_settings["schema_version"]
      schema_version = integer_param(schema_version, "client_settings.schema_version") unless schema_version.nil?

      { settings_changes: settings, schema_version: schema_version }
    end
end
