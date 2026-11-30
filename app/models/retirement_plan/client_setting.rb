# Planner settings an API client keeps for a retirement plan that the plan's
# own columns cannot express, such as tax and spending changes. The server
# stores and validates them but does not compute with them.
#
# method, stocks, rule and floor predate the plan's own projection columns.
# They are still accepted and stored, and a change to one is applied to its
# column (see RetirementPlan::Editor::LEGACY_SETTINGS), which is what the
# server computes with.
#
# The keys are a closed, versioned list, so a client cannot park arbitrary
# data here and two clients agree on what each key means. A new key or a
# changed meaning gets a new schema version.
#
# The row also holds the plan's lock version for API edits: every change made
# through RetirementPlan::Editor bumps it under the plan's row lock, so it is
# managed there rather than by Active Record's optimistic locking.
class RetirementPlan::ClientSetting < ApplicationRecord
  self.lock_optimistically = false

  belongs_to :retirement_plan

  RULES = %w[constant guardrails vpw percent].freeze
  METHODS = %w[monte_carlo bootstrap historical].freeze
  RETURNS_ADJUSTMENTS = [ BigDecimal("0"), BigDecimal("-0.01"), BigDecimal("-0.02") ].freeze
  MAX_AGE = 120
  MAX_SPENDING_STEPS = 50
  MAX_LABEL_LENGTH = 100
  MAX_EXCLUDED_ACCOUNTS = 500

  # schema_version => { key => validator }. Each validator returns an error
  # message, or nil when the value is acceptable.
  SCHEMAS = {
    1 => {
      "stocks" => ->(v) { number_between(v, 0, 1) },
      "rule" => ->(v) { one_of(v, RULES) },
      "floor" => ->(v) { number_between(v, 0, nil) },
      "method" => ->(v) { one_of(v, METHODS) },
      "savings_amount" => ->(v) { number_between(v, 0, nil) },
      "balance_override" => ->(v) { number_between(v, 0, nil) },
      "excluded_account_ids" => ->(v) { uuid_list(v) },
      "tax_rate" => ->(v) { number_between(v, 0, BigDecimal("0.6")) },
      "returns_adjustment" => ->(v) { returns_adjustment(v) },
      "spending_change" => ->(v) { spending_change(v) },
      "spending_steps" => ->(v) { spending_steps(v) }
    }.freeze
  }.freeze

  CURRENT_SCHEMA_VERSION = SCHEMAS.keys.max

  validates :retirement_plan_id, uniqueness: true
  validates :schema_version, inclusion: { in: SCHEMAS.keys, message: "must be one of #{SCHEMAS.keys.join(', ')}" }
  validates :lock_version, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :settings_match_schema

  # Merges `changes` into the stored settings key by key; a key set to nil is
  # removed. Validation happens on save.
  def merge_settings(changes)
    merged = (settings || {}).dup
    changes.each do |key, value|
      value.nil? ? merged.delete(key.to_s) : merged[key.to_s] = value
    end
    self.settings = merged
  end

  class << self
    private
      def number?(value)
        value.is_a?(Numeric) && !(value.is_a?(Float) && (value.nan? || value.infinite?))
      end

      def number_between(value, min, max)
        return "must be a number" unless number?(value)
        return "must be at least #{min}" if min && value < min
        return "must be at most #{max}" if max && value > max

        nil
      end

      def whole_number_between(value, min, max)
        return "must be a whole number" unless value.is_a?(Integer)

        number_between(value, min, max)
      end

      def one_of(value, allowed)
        "must be one of #{allowed.join(', ')}" unless allowed.include?(value)
      end

      def uuid_list(value)
        return "must be an array of account ids" unless value.is_a?(Array)
        return "must have at most #{MAX_EXCLUDED_ACCOUNTS} ids" if value.size > MAX_EXCLUDED_ACCOUNTS
        return "must contain only UUIDs" unless value.all? { |id| id.is_a?(String) && UuidFormat.valid?(id) }
        return "must not repeat an id" unless value.uniq.size == value.size

        nil
      end

      def returns_adjustment(value)
        return "must be a number" unless number?(value)

        "must be one of 0, -0.01, -0.02" unless RETURNS_ADJUSTMENTS.include?(BigDecimal(value.to_s))
      end

      def exact_keys(value, required, optional = [])
        return "must be an object" unless value.is_a?(Hash)

        keys = value.keys.map(&:to_s)
        missing = required - keys
        unknown = keys - required - optional
        return "is missing #{missing.join(', ')}" if missing.any?
        return "has unknown keys #{unknown.join(', ')}" if unknown.any?

        nil
      end

      def spending_change(value)
        exact_keys(value, %w[rate from_age]) ||
          prefixed("rate", number_between(value["rate"], -1, 1)) ||
          prefixed("from_age", whole_number_between(value["from_age"], 0, MAX_AGE))
      end

      def spending_steps(value)
        return "must be an array" unless value.is_a?(Array)
        return "must have at most #{MAX_SPENDING_STEPS} steps" if value.size > MAX_SPENDING_STEPS

        value.each_with_index do |step, index|
          error = spending_step(step)
          return "step #{index} #{error}" if error
        end
        nil
      end

      def spending_step(step)
        exact_keys(step, %w[label amount from_age], %w[to_age]) ||
          label(step["label"]) ||
          prefixed("amount", number?(step["amount"]) ? nil : "must be a number") ||
          prefixed("from_age", whole_number_between(step["from_age"], 0, MAX_AGE)) ||
          to_age(step)
      end

      def label(value)
        return "label must be text" unless value.is_a?(String) && value.strip.present?

        "label must be at most #{MAX_LABEL_LENGTH} characters" if value.length > MAX_LABEL_LENGTH
      end

      def to_age(step)
        value = step["to_age"]
        return nil if value.nil?

        prefixed("to_age", whole_number_between(value, step["from_age"], MAX_AGE))
      end

      def prefixed(key, error)
        error && "#{key} #{error}"
      end
  end

  private
    def settings_match_schema
      unless settings.is_a?(Hash)
        errors.add(:settings, "must be an object")
        return
      end

      schema = SCHEMAS[schema_version]
      return if schema.nil?

      settings.each do |key, value|
        validator = schema[key.to_s]
        if validator.nil?
          errors.add(:settings, "#{key} is not a supported setting in schema version #{schema_version}")
        elsif (error = validator.call(value))
          errors.add(:settings, "#{key} #{error}")
        end
      end
    end
end
