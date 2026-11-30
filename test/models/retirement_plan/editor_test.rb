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

  private

    def editor
      @editor ||= RetirementPlan::Editor.new(@user)
    end
end
