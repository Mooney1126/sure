require "test_helper"

class RetirementPlan::EditorTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_member)
    RetirementPlan.where(user: @user).delete_all
    AccountShare.where(user: @user).delete_all
  end

  test "the first update saves the plan and its settings at lock version 1" do
    plan = editor.update!(lock_version: 0, attributes: { "birth_year" => 1980 }, settings_changes: { "rule" => "vpw" })

    assert plan.persisted?
    assert_equal 1980, plan.birth_year
    assert_equal 1, editor.lock_version
    assert_equal({ "rule" => "vpw" }, editor.client_setting.settings)
  end

  test "every update moves the lock version, and an old one is stale" do
    editor.update!(lock_version: 0)
    RetirementPlan::Editor.new(@user).update!(lock_version: 1, attributes: { "end_age" => 100 })

    assert_raises(RetirementPlan::Editor::StaleLockVersion) do
      RetirementPlan::Editor.new(@user).update!(lock_version: 1, attributes: { "end_age" => 80 })
    end
    assert_equal 100, RetirementPlan.find_by!(user: @user).end_age
    assert_equal 2, RetirementPlan::Editor.new(@user).lock_version
  end

  test "an invalid plan or setting saves neither" do
    error = assert_raises(RetirementPlan::Editor::Invalid) do
      editor.update!(lock_version: 0, attributes: { "end_age" => 30 }, settings_changes: { "nope" => 1 })
    end

    assert error.messages.any? { |m| m.start_with?("End age") }
    assert error.messages.any? { |m| m.include?("nope is not a supported setting") }
    assert_not RetirementPlan.exists?(user: @user)
  end

  test "attributes outside the client's columns are refused" do
    assert_raises(RetirementPlan::Editor::Invalid) { editor.update!(lock_version: 0, attributes: { "user_id" => users(:family_admin).id }) }
  end

  test "a plan another request created since it was read is a stale lock" do
    editor.plan # read unsaved, at lock version 0
    RetirementPlan::Editor.new(@user).update!(lock_version: 0, attributes: { "birth_year" => 1970 })

    assert_raises(RetirementPlan::Editor::StaleLockVersion) { editor.update!(lock_version: 0, attributes: { "birth_year" => 1990 }) }
    assert_equal 1970, RetirementPlan.find_by!(user: @user).birth_year
  end

  test "replacing funding accounts refuses ineligible ids and keeps the old links" do
    good = Account.create!(family: @user.family, owner: @user, accountable: Depository.new, name: "Cash", currency: "USD", balance: 1)
    car = Account.create!(family: @user.family, owner: @user, accountable: Vehicle.new, name: "Car", currency: "USD", balance: 1)
    editor.replace_funding_accounts!([ good.id ])

    assert_raises(RetirementPlan::Editor::Invalid) { editor.replace_funding_accounts!([ car.id ]) }
    assert_equal [ good.id ], RetirementPlan.find_by!(user: @user).funding_links.pluck(:account_id)
  end

  test "the projection settings are plan columns a client may set" do
    plan = editor.update!(lock_version: 0, attributes: { "projection_method" => "bootstrap", "stock_share" => 0.8, "annual_fee" => 0.002,
                                                         "withdrawal_strategy" => "guardrails", "spending_floor" => 30_000 })

    assert_equal [ "bootstrap", BigDecimal("0.8"), BigDecimal("0.002"), "guardrails", BigDecimal("30000") ],
                 [ plan.projection_method, plan.stock_share, plan.annual_fee, plan.withdrawal_strategy, plan.spending_floor ]
  end

  test "an older client's method, stocks, rule and floor settings are applied to the columns and still stored" do
    settings = { "method" => "monte_carlo", "stocks" => 0.9, "rule" => "vpw", "floor" => 25_000 }
    plan = editor.update!(lock_version: 0, settings_changes: settings)

    assert_equal [ "parametric", BigDecimal("0.9"), "vpw", BigDecimal("25000") ],
                 [ plan.projection_method, plan.stock_share, plan.withdrawal_strategy, plan.spending_floor ]
    assert_equal settings, editor.client_setting.settings
  end

  test "a column set in the same change wins over the older setting, and removing a setting leaves the column" do
    plan = editor.update!(lock_version: 0, attributes: { "withdrawal_strategy" => "percent" }, settings_changes: { "rule" => "vpw" })
    assert_equal "percent", plan.withdrawal_strategy

    plan = RetirementPlan::Editor.new(@user).update!(lock_version: 1, settings_changes: { "rule" => nil })
    assert_equal "percent", plan.withdrawal_strategy
  end

  test "an invalid projection setting is refused" do
    error = assert_raises(RetirementPlan::Editor::Invalid) do
      editor.update!(lock_version: 0, attributes: { "projection_method" => "tarot", "stock_share" => 1.5, "annual_fee" => 0.2,
                                                    "withdrawal_strategy" => "yolo", "spending_floor" => -1 })
    end

    assert_equal 5, error.messages.size
  end

  private

    def editor
      @editor ||= RetirementPlan::Editor.new(@user)
    end
end
