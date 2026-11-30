require "test_helper"

# The chance-of-success section: a lazy frame on the planner page, run inline
# by its own request and cached.
class RetirementPlans::OutlookTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    RetirementPlan.where(user: [ @user, users(:family_member) ]).delete_all
    sign_in @user
    ensure_tailwind_build
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 90, retirement_date: Date.new(2045, 1, 1))
    @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000, source: "manual")
  end

  test "the page holds a lazy frame for the run and runs nothing itself" do
    RetirementPlan::OutlookCache.expects(:fetch).never
    RetirementPlan::Outlook.expects(:new).never

    get retirement_plan_url

    assert_select "turbo-frame#retirement-plan-outlook-frame[loading='lazy'][src='#{outlook_retirement_plan_path(as_of: Date.current.iso8601)}']"
    assert_select "[data-success-rate]", count: 0
  end

  test "the frame shows the plan's real run" do
    get outlook_retirement_plan_url

    assert_response :success
    assert_select "turbo-frame#retirement-plan-outlook-frame #retirement-plan-outlook [data-success-percent]"
    assert_select "[data-outlook-method='historical'][data-outlook-strategy='constant']"
    assert_select "[data-retired-years='25']", 1, "retiring at 65 with an end age of 90"
    assert_select "#retirement-plan-fan-chart[data-controller='retirement-fan-chart']"
    assert_select "#retirement-plan-percentiles tbody tr"
    assert_select "[data-cohort='1929']"
    assert_select "[data-cohort='1966']"
    assert_select "[data-worst-cohort]"
    assert_select "[data-outlook-assumptions]", text: /60% stocks/
  end

  test "a cached result is shown again without running" do
    RetirementPlan.any_instance.expects(:outlook_result).once.returns(
      status: :no_retirement_spending, method: "historical", requested_method: "historical",
      withdrawal_strategy: "constant", flexible: false, retirement_year: 2045
    )

    2.times do
      get outlook_retirement_plan_url
      assert_select "[data-outlook-no-spending]"
    end
  end

  test "with no spending once retired the frame says so instead of a success rate" do
    @plan.streams.update_all(end_year: 2040)

    get outlook_retirement_plan_url

    assert_select "[data-outlook-no-spending]"
    assert_select "[data-success-rate]", count: 0
  end

  test "the frame runs on the page's date, and only a recent one" do
    { Date.yesterday => Date.yesterday, Date.current => Date.current,
      Date.current - 10 => Date.current, Date.tomorrow => Date.current, "not-a-date" => Date.current }.each do |given, used|
      RetirementPlan::OutlookCache.expects(:fetch).with(anything, as_of: used).returns(nil)
      get outlook_retirement_plan_url(as_of: given.to_s)
      assert_response :success
    end
  end

  test "without a saved plan of their own the frame is not found, whoever else has one" do
    RetirementPlan.create!(user: users(:family_member), birth_year: 1980, retirement_date: Date.new(2045, 1, 1))
    @plan.destroy!

    get outlook_retirement_plan_url

    assert_response :not_found
  end

  test "a plan that cannot be run has no section, and its frame says so" do
    @plan.update!(birth_year: nil)

    get retirement_plan_url
    assert_select "#retirement-plan-outlook-frame", count: 0

    get outlook_retirement_plan_url
    assert_select "[data-outlook-unavailable]"
  end

  test "in FIRE mode the confident year leads, with the median-markets year beside it" do
    @plan.update!(mode: "fire")
    RetirementPlan::Outlook.any_instance.stubs(:search).returns(confident_year: 2040, median_year: 2036)

    get outlook_retirement_plan_url

    assert_select "[data-confident-year='2040']"
    assert_select "[data-median-year='2036']"
    assert_select "[data-success-rate]"
  end

  test "a user without preview access is turned away from the frame before anything runs" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    RetirementPlan::OutlookCache.expects(:fetch).never

    get outlook_retirement_plan_url

    assert_redirected_to root_path
  end
end
