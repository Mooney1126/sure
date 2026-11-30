class AddProjectionSettingsToRetirementPlans < ActiveRecord::Migration[8.1]
  # The chance-of-success projection's settings: how markets are modelled
  # (projection_method), the asset mix and fee the returns are built from, how
  # retirement spending responds to markets (withdrawal_strategy and its
  # spending_floor, an annual amount in today's money), and whether the plan
  # keeps its own return assumptions (custom_returns) instead of the ones
  # derived from the mix and market history.
  #
  # Existing plans whose expected return or volatility differ from the old
  # defaults (5% and 12%) were set by the user, so they keep them. Settings an
  # API client parked in the client settings for these (method, stocks, rule,
  # floor) are copied into the columns, which the server now computes with.
  def up
    change_table :retirement_plans, bulk: true do |t|
      t.string :projection_method, null: false, default: "historical"
      t.decimal :stock_share, precision: 5, scale: 4, null: false, default: "0.6"
      t.decimal :annual_fee, precision: 5, scale: 4, null: false, default: "0.001"
      t.string :withdrawal_strategy, null: false, default: "constant"
      t.decimal :spending_floor, precision: 19, scale: 4
      t.boolean :custom_returns, null: false, default: false
    end

    add_check_constraint :retirement_plans, "projection_method IN ('historical', 'bootstrap', 'parametric')",
                         name: "chk_retirement_plans_projection_method"
    add_check_constraint :retirement_plans, "stock_share >= 0 AND stock_share <= 1", name: "chk_retirement_plans_stock_share"
    add_check_constraint :retirement_plans, "annual_fee >= 0 AND annual_fee <= 0.05", name: "chk_retirement_plans_annual_fee"
    add_check_constraint :retirement_plans, "withdrawal_strategy IN ('constant', 'guardrails', 'percent', 'vpw')",
                         name: "chk_retirement_plans_withdrawal_strategy"
    add_check_constraint :retirement_plans, "spending_floor IS NULL OR spending_floor >= 0", name: "chk_retirement_plans_spending_floor"

    execute <<~SQL
      UPDATE retirement_plans
      SET custom_returns = TRUE
      WHERE expected_annual_return <> 0.05 OR return_volatility <> 0.12
    SQL

    execute <<~SQL
      UPDATE retirement_plans p
      SET projection_method = CASE s.settings->>'method'
            WHEN 'monte_carlo' THEN 'parametric' WHEN 'bootstrap' THEN 'bootstrap' WHEN 'historical' THEN 'historical'
            ELSE p.projection_method END,
          stock_share = CASE WHEN jsonb_typeof(s.settings->'stocks') = 'number'
                              AND (s.settings->>'stocks')::numeric BETWEEN 0 AND 1
            THEN ROUND((s.settings->>'stocks')::numeric, 4) ELSE p.stock_share END,
          withdrawal_strategy = CASE WHEN s.settings->>'rule' IN ('constant', 'guardrails', 'percent', 'vpw')
            THEN s.settings->>'rule' ELSE p.withdrawal_strategy END,
          spending_floor = CASE WHEN jsonb_typeof(s.settings->'floor') = 'number'
                                 AND (s.settings->>'floor')::numeric >= 0
            THEN (s.settings->>'floor')::numeric ELSE p.spending_floor END
      FROM retirement_plan_client_settings s
      WHERE s.retirement_plan_id = p.id
    SQL
  end

  def down
    %w[projection_method stock_share annual_fee withdrawal_strategy spending_floor].each do |column|
      remove_check_constraint :retirement_plans, name: "chk_retirement_plans_#{column}"
    end
    change_table :retirement_plans, bulk: true do |t|
      t.remove :projection_method, :stock_share, :annual_fee, :withdrawal_strategy, :spending_floor, :custom_returns
    end
  end
end
