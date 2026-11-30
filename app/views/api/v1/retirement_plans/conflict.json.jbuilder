# frozen_string_literal: true

json.error "conflict"
json.message "The retirement plan has changed since lock_version was read; the current plan is attached"
json.retirement_plan do
  json.partial! "api/v1/retirement_plans/retirement_plan", plan: @editor.plan, client_setting: @editor.client_setting
end
