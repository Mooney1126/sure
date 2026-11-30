# frozen_string_literal: true

# The spending and income streams of the caller's own retirement plan. A
# stream created here is a manual one; seeded streams can be edited and
# deleted like any other.
class Api::V1::RetirementPlanStreamsController < Api::V1::BaseController
  include Api::V1::RetirementPlanApi

  # The payload's keys are checked strictly, so nothing is wrapped for us.
  wrap_parameters false

  STREAM_ATTRIBUTES = %w[kind name annual_amount currency start_year end_year indexed valued_on account_id].freeze

  before_action :ensure_write_scope, :reject_guest_writes!
  before_action :set_stream, only: %i[update destroy]

  def create
    attributes = stream_attributes
    @stream = editor.persisted_plan!.streams.new(attributes.merge("source" => "manual"))
    save_stream(:created)
  end

  def update
    @stream.assign_attributes(stream_attributes)
    save_stream(:ok)
  end

  def destroy
    @stream.destroy!
    head :no_content
  end

  private

    def set_stream
      plan = RetirementPlan.find_by(user: current_resource_owner)
      raise ActiveRecord::RecordNotFound unless plan && valid_uuid?(params[:id])

      @stream = plan.streams.find(params[:id])
    end

    def save_stream(status)
      if @stream.save
        render "api/v1/retirement_plans/stream", status: status
      else
        render_validation_errors(@stream.errors.full_messages)
      end
    end

    def stream_attributes
      attributes = scalar_attributes(object_param(params, :stream, required: true), STREAM_ATTRIBUTES, "stream")
      date_attribute!(attributes, "valued_on")

      if attributes.key?("indexed") && ![ true, false ].include?(attributes["indexed"])
        raise InvalidParamError, "indexed must be true or false"
      end

      if attributes["account_id"].present? && !valid_uuid?(attributes["account_id"])
        raise InvalidParamError, "account_id must be an account id"
      end

      if attributes.key?("currency")
        begin
          attributes["currency"] = Money::Currency.new(attributes["currency"].to_s).iso_code
        rescue Money::Currency::UnknownCurrencyError, ArgumentError
          raise InvalidParamError, "currency must be an ISO 4217 currency code"
        end
      end

      attributes
    end
end
