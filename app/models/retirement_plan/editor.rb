# Changes a user's retirement plan on behalf of an API client.
#
# A plan does not exist until it is first changed (RetirementPlan.for never
# writes), so every change here saves it first if needed and then seeds its
# streams once, as the planner does after a save.
#
# Settings changes carry the lock version the client last read. The version
# lives on the plan's RetirementPlan::ClientSetting row and moves on every
# settings change, so two clients editing the same plan cannot overwrite each
# other unseen. Streams and funding accounts are separate resources and do not
# move it.
class RetirementPlan::Editor
  class StaleLockVersion < StandardError; end

  class Invalid < StandardError
    attr_reader :messages

    def initialize(messages)
      @messages = Array(messages)
      super(@messages.join(", "))
    end
  end

  # The plan columns a client may set. streams_seeded_on and user_id are the
  # server's.
  PLAN_ATTRIBUTES = %w[
    safe_withdrawal_rate expected_annual_return savings_rate retirement_date
    birth_year end_age inflation_rate mode return_volatility success_target
    projection_method stock_share annual_fee withdrawal_strategy spending_floor custom_returns
  ].freeze

  # Client settings an older client keeps for what are now plan columns. A
  # change to one of them is applied to its column too, unless the same
  # change sets the column itself, so the server computes with what such a
  # client chose. The setting itself is still stored as sent.
  LEGACY_SETTINGS = {
    "method" => [ "projection_method", ->(value) { value == "monte_carlo" ? "parametric" : value } ],
    "stocks" => [ "stock_share", ->(value) { value } ],
    "rule" => [ "withdrawal_strategy", ->(value) { value } ],
    "floor" => [ "spending_floor", ->(value) { value } ]
  }.freeze

  attr_reader :user

  def initialize(user, as_of: Date.current)
    @user = user
    @as_of = as_of
  end

  def plan
    @plan ||= RetirementPlan.for(user)
  end

  def client_setting
    return nil if plan.new_record?

    @client_setting ||= RetirementPlan::ClientSetting.find_by(retirement_plan: plan)
  end

  # 0 for a plan with no settings row yet, so a client creating the plan
  # sends the version it read.
  def lock_version
    client_setting&.lock_version || 0
  end

  # `attributes`: plan columns from PLAN_ATTRIBUTES. `settings_changes`: the
  # client settings keys to merge (nil removes one). `schema_version`: the
  # client settings schema the keys follow, or nil to keep the stored one.
  def update!(lock_version:, attributes: {}, settings_changes: {}, schema_version: nil)
    unknown = attributes.keys.map(&:to_s) - PLAN_ATTRIBUTES
    raise Invalid, "Unknown retirement plan attributes: #{unknown.join(', ')}" if unknown.any?

    RetirementPlan.transaction do
      current = locked_plan
      setting = RetirementPlan::ClientSetting.find_or_initialize_by(retirement_plan: current) if current.persisted?
      setting ||= RetirementPlan::ClientSetting.new(retirement_plan: current)
      raise StaleLockVersion if lock_version != setting.lock_version

      current.assign_attributes(legacy_attributes(settings_changes, attributes).merge(attributes))
      setting.schema_version = schema_version unless schema_version.nil?
      setting.merge_settings(settings_changes)
      setting.lock_version += 1

      validate!(current, setting)
      current.save!
      setting.save!
      current.seed_streams!(as_of: @as_of)
      @plan = current
      @client_setting = setting
    end

    plan
  rescue ActiveRecord::RecordNotUnique
    # Another request created the plan or its settings row first.
    reset
    raise StaleLockVersion
  end

  # The plan, saved and seeded, for a change to one of its parts.
  def persisted_plan!
    return plan if plan.persisted?

    RetirementPlan.transaction do
      plan.save!
      plan.seed_streams!(as_of: @as_of)
    end
    plan
  rescue ActiveRecord::RecordNotUnique
    reset
    plan
  end

  # Replaces the accounts that fund the plan. An empty list goes back to the
  # default set. Every id must be one the plan may be funded from.
  def replace_funding_accounts!(account_ids)
    ids = account_ids.uniq
    target = persisted_plan!
    eligible = target.eligible_funding_accounts.where(id: ids).pluck(:id)
    ineligible = ids - eligible
    raise Invalid, "Accounts cannot fund this plan: #{ineligible.join(', ')}" if ineligible.any?

    target.with_lock do
      target.funding_links.where.not(account_id: ids).destroy_all
      (ids - target.funding_links.pluck(:account_id)).each { |id| target.funding_links.create!(account_id: id) }
    end
    target.funding_links.reset
    target
  end

  private
    def locked_plan
      existing = RetirementPlan.lock.find_by(user: user)
      existing || RetirementPlan.new(user: user)
    end

    def legacy_attributes(settings_changes, attributes)
      settings_changes.each_with_object({}) do |(key, value), legacy|
        column, convert = LEGACY_SETTINGS[key.to_s]
        next if column.nil? || value.nil? || attributes.keys.map(&:to_s).include?(column)

        legacy[column] = convert.call(value)
      end
    end

    def validate!(plan, setting)
      plan_valid = plan.valid?
      setting_valid = setting.valid?
      return if plan_valid && setting_valid

      raise Invalid, plan.errors.full_messages + setting.errors.full_messages
    end

    def reset
      @plan = nil
      @client_setting = nil
    end
end
