class CreateRetirementPlanClientSettings < ActiveRecord::Migration[8.1]
  def change
    # Planner settings a client keeps that the retirement plan's own columns
    # cannot express, and the plan's optimistic lock for API edits. One row per
    # plan, written only through the API.
    create_table :retirement_plan_client_settings, id: :uuid do |t|
      t.references :retirement_plan, null: false, type: :uuid, index: { unique: true },
                                     foreign_key: { on_delete: :cascade }
      t.integer :schema_version, null: false, default: 1
      t.jsonb :settings, null: false, default: {}
      t.integer :lock_version, null: false, default: 0

      t.timestamps
    end
  end
end
