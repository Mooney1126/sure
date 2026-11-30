require "test_helper"

class RetirementPlan::ClientSettingTest < ActiveSupport::TestCase
  setup do
    RetirementPlan.where(user: users(:family_member)).delete_all
    @plan = RetirementPlan.create!(user: users(:family_member))
  end

  test "accepts every setting in schema version 1" do
    setting = build(
      "stocks" => 0.7, "rule" => "guardrails", "floor" => 30_000, "method" => "bootstrap",
      "savings_amount" => 1_500, "balance_override" => 0, "excluded_account_ids" => [ SecureRandom.uuid ],
      "tax_rate" => 0.6, "returns_adjustment" => -0.01,
      "spending_change" => { "rate" => -0.02, "from_age" => 75 },
      "spending_steps" => [ { "label" => "Kids leave", "amount" => -8_000, "from_age" => 55 },
                            { "label" => "Travel", "amount" => 10_000, "from_age" => 60, "to_age" => 70 } ]
    )

    assert setting.valid?, setting.errors.full_messages.inspect
  end

  test "refuses a key outside the schema" do
    setting = build("stocks" => 0.5, "leverage" => 2)

    assert_not setting.valid?
    assert_includes setting.errors.full_messages, "Settings leverage is not a supported setting in schema version 1"
  end

  test "holds each setting to its bounds" do
    {
      "stocks" => [ 1.01, -0.1, "0.5" ],
      "rule" => [ "yolo" ],
      "floor" => [ -1 ],
      "method" => [ "astrology" ],
      "savings_amount" => [ -5 ],
      "balance_override" => [ -1 ],
      "excluded_account_ids" => [ "abc", [ "abc" ], [ id = SecureRandom.uuid, id ] ],
      "tax_rate" => [ 0.61 ],
      "returns_adjustment" => [ -0.03, 0.01 ],
      "spending_change" => [ { "rate" => 0.01 }, { "rate" => 2, "from_age" => 70 }, { "rate" => 0, "from_age" => 70.5 },
                             { "rate" => 0, "from_age" => 70, "extra" => 1 } ],
      "spending_steps" => [ {}, [ { "label" => "", "amount" => 1, "from_age" => 60 } ],
                            [ { "label" => "X", "amount" => 1, "from_age" => 60, "to_age" => 59 } ],
                            [ { "label" => "X", "amount" => "1", "from_age" => 60 } ],
                            Array.new(51) { { "label" => "X", "amount" => 1, "from_age" => 60 } } ]
    }.each do |key, values|
      values.each do |value|
        assert_not build(key => value).valid?, "#{key}: #{value.inspect} should be refused"
      end
    end
  end

  test "refuses a schema version it does not know" do
    setting = RetirementPlan::ClientSetting.new(retirement_plan: @plan, schema_version: 2)

    assert_not setting.valid?
    assert setting.errors.of_kind?(:schema_version, :inclusion)
  end

  test "merging settings replaces keys and removes those set to nil" do
    setting = build("stocks" => 0.5, "rule" => "vpw")
    setting.merge_settings("stocks" => 0.6, "rule" => nil, floor: 10)

    assert_equal({ "stocks" => 0.6, "floor" => 10 }, setting.settings)
  end

  test "one settings row per plan, removed with the plan" do
    RetirementPlan::ClientSetting.create!(retirement_plan: @plan)

    assert_not RetirementPlan::ClientSetting.new(retirement_plan: @plan).valid?

    @plan.destroy!
    assert_not RetirementPlan::ClientSetting.exists?(retirement_plan_id: @plan.id)
  end

  private

    def build(settings)
      RetirementPlan::ClientSetting.new(retirement_plan: @plan, settings: settings)
    end
end
