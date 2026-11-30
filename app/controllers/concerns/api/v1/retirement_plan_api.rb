# frozen_string_literal: true

# Shared by the retirement plan endpoints: the caller's own plan, the write
# guards, and how request values are checked before the models see them.
module Api::V1::RetirementPlanApi
  extend ActiveSupport::Concern

  class InvalidParamError < StandardError
    attr_reader :messages

    def initialize(messages)
      @messages = Array(messages)
      super(@messages.join(", "))
    end
  end

  included do
    rescue_from InvalidParamError, RetirementPlan::Editor::Invalid do |error|
      render_validation_errors(error.messages)
    end

    # A year or amount past what the column holds.
    rescue_from ActiveModel::RangeError, ActiveRecord::RangeError do |_error|
      render_validation_errors([ "A value is out of range" ])
    end
  end

  private

    def ensure_write_scope
      authorize_scope!(:write)
    end

    def editor
      @editor ||= RetirementPlan::Editor.new(current_resource_owner)
    end

    def render_validation_errors(messages)
      render_json({ error: "validation_failed", message: messages.join(", "), errors: messages },
                  status: :unprocessable_entity)
    end

    # The object under `key`, as a plain hash with string keys; `{}` when the
    # key is absent and `required` is false.
    def object_param(container, key, required: false)
      unless container.key?(key)
        raise InvalidParamError, "#{key} is required" if required

        return {}
      end

      value = container[key]
      value = value.to_unsafe_h if value.is_a?(ActionController::Parameters)
      raise InvalidParamError, "#{key} must be an object" unless value.is_a?(Hash)

      value.to_h.stringify_keys
    end

    # Rejects keys outside `allowed` and values that are objects or arrays.
    def scalar_attributes(hash, allowed, label)
      unknown = hash.keys - allowed
      raise InvalidParamError, "Unknown #{label} attributes: #{unknown.join(', ')}" if unknown.any?

      nested = hash.select { |_key, value| value.is_a?(Hash) || value.is_a?(Array) }.keys
      raise InvalidParamError, "#{nested.join(', ')} must not be an object or array" if nested.any?

      hash
    end

    # Replaces a date string with a Date. Anything else but null is refused,
    # rather than cast to nil.
    def date_attribute!(hash, key)
      return unless hash.key?(key) && !hash[key].nil?

      date = parse_date(hash[key])
      raise InvalidParamError, "#{key} must be an ISO 8601 date (YYYY-MM-DD)" if date.nil?

      hash[key] = date
    end

    def integer_param(value, name)
      return value if value.is_a?(Integer)
      return value.to_i if value.is_a?(String) && value.match?(/\A\d+\z/)

      raise InvalidParamError, "#{name} must be a whole number"
    end
end
