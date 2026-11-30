class AddAmountEditedToRetirementPlanStreams < ActiveRecord::Migration[8.1]
  # Whether the user has changed the amount of the plan's seeded living-costs
  # line. Existing rows read false: stored data cannot tell an amount edit from
  # another edit, so such a line counts once its amount is next saved.
  def change
    add_column :retirement_plan_streams, :amount_edited, :boolean, null: false, default: false
  end
end
