require "test_helper"

class RetirementPlan::OutlookCacheTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    RetirementPlan.where(user: @user).delete_all
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 90, retirement_date: Date.new(2045, 1, 1))
    @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000, source: "manual")
    @as_of = Date.new(2026, 11, 23)
  end

  # A fresh instance, as each request gets: the plan memoises its converted streams.
  def plan
    RetirementPlan.find(@plan.id)
  end

  def key
    RetirementPlan::OutlookCache.key(plan, as_of: @as_of)
  end

  test "the first fetch runs the plan and the next one reads it back" do
    RetirementPlan::Outlook.any_instance.expects(:result).once.returns(success_rate: 0.9)

    first = RetirementPlan::OutlookCache.fetch(plan, as_of: @as_of)
    second = RetirementPlan::OutlookCache.fetch(plan, as_of: @as_of)

    assert_equal 0.9, first[:success_rate]
    assert_equal first, second
  end

  test "the cached result is the plan's own" do
    assert_equal plan.outlook_result(as_of: @as_of), RetirementPlan::OutlookCache.fetch(plan, as_of: @as_of)
  end

  test "a plan with nothing to run caches nothing, so a later fetch tries again" do
    RetirementPlan.any_instance.expects(:outlook_result).twice.returns(nil)

    2.times { assert_nil RetirementPlan::OutlookCache.fetch(plan, as_of: @as_of) }
  end

  test "the key carries the cache's version" do
    assert_includes key, "/v#{RetirementPlan::OutlookCache::VERSION}/"
  end

  test "the key is the same for the same inputs, and changes with each input the run reads" do
    assert_equal key, key

    changes = {
      "the method" => -> { @plan.update!(projection_method: "bootstrap") },
      "the mix" => -> { @plan.update!(stock_share: BigDecimal("0.8")) },
      "the fee" => -> { @plan.update!(annual_fee: BigDecimal("0.002")) },
      "the strategy" => -> { @plan.update!(withdrawal_strategy: "vpw") },
      "the floor" => -> { @plan.update!(spending_floor: 20_000) },
      "custom returns" => -> { @plan.update!(custom_returns: true) },
      "the target" => -> { @plan.update!(success_target: BigDecimal("0.8")) },
      "a stream" => -> { @plan.streams.create!(kind: "income", name: "Pension", annual_amount: 12_000, source: "manual") },
      "the date" => -> { @as_of = @as_of.next_day },
      "spending" => -> { IncomeStatement.any_instance.stubs(:median_expense).returns(BigDecimal("1234")) },
      "the funded assets" => -> { RetirementPlan.any_instance.stubs(:funding_total).returns(BigDecimal("98765")) },
      "the market history" => -> { RetirementPlan::MarketHistory.default.stubs(:digest).returns("other") }
    }
    changes.each do |what, change|
      before = key
      change.call
      assert_not_equal before, key, "changing #{what} must change the key"
    end
  end
end
