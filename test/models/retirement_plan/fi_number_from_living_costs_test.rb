require "test_helper"

# The FI number follows the living-costs line once the user has changed its
# amount (#5928): median spending of 3,000 a month is 36,000 a year; at 4%
# that is an FI number of 900,000, and a line edited to 30,000 makes it
# 750,000.
class RetirementPlan::FiNumberFromLivingCostsTest < ActiveSupport::TestCase
  include EntriesTestHelper

  AS_OF = Date.new(2026, 3, 15)

  setup do
    @family = families(:dylan_family)
    @member = users(:family_member)
    RetirementPlan.where(user: @member).delete_all
    AccountShare.where(user: @member).delete_all

    @account = Account.create!(family: @family, owner: @member, accountable: Depository.new,
                               name: "Checking #{SecureRandom.hex(3)}", currency: "USD", balance: 250_000)
    Balance.create!(account: @account, date: AS_OF, balance: 250_000, currency: "USD")
    (1..12).each { |i| create_transaction(account: @account, date: (AS_OF.beginning_of_month << i) + 5, amount: 3_000) }

    @plan = RetirementPlan.create!(user: @member, birth_year: 1980, safe_withdrawal_rate: BigDecimal("0.04"),
                                   retirement_date: Date.new(2040, 1, 1))
    travel_to(AS_OF) { @plan.seed_streams!(as_of: AS_OF) }
    @line = @plan.streams.find_by!(source: "seeded_living_costs")
  end

  test "an edited living-costs line sets the FI number" do
    edit_line(annual_amount: 30_000)

    projection = projection_now
    assert_in_delta 750_000, projection.fi_number, 0.01
    assert_equal :stream, projection.living_costs_source
    assert_in_delta BigDecimal("250000") / 750_000, projection.progress, 0.0001
  end

  test "a line never edited keeps the 12-month figure" do
    assert_equal BigDecimal("36000"), @line.annual_amount
    assert_not @line.amount_edited?

    projection = projection_now
    assert_in_delta 900_000, projection.fi_number, 0.01
    assert_equal :spending, projection.living_costs_source
  end

  test "an edited line that starts after the first year of retirement does not count" do
    edit_line(annual_amount: 30_000, start_year: 2041)

    assert_in_delta 900_000, projection_now.fi_number, 0.01
  end

  test "an edited line that ends part-way through retirement counts in full" do
    edit_line(annual_amount: 30_000, end_year: 2045)

    assert_in_delta 750_000, projection_now.fi_number, 0.01
  end

  test "an edited line that ends before retirement does not count" do
    edit_line(annual_amount: 30_000, end_year: 2039)

    assert_in_delta 900_000, projection_now.fi_number, 0.01
  end

  test "an edited line changed to income, or deleted, does not count" do
    edit_line(annual_amount: 30_000, kind: "income")
    assert_in_delta 900_000, projection_now.fi_number, 0.01

    @line.destroy!
    assert_in_delta 900_000, RetirementPlan.find(@plan.id).projection(as_of: AS_OF).fi_number, 0.01
  end

  test "a traditional plan with no retirement date keeps the 12-month figure; a FIRE plan checks the reference year" do
    edit_line(annual_amount: 30_000)
    @plan.update!(retirement_date: nil)
    assert_in_delta 900_000, projection_now.fi_number, 0.01

    @plan.update!(mode: "fire")
    assert_in_delta 750_000, projection_now.fi_number, 0.01
  end

  test "an indexed line is grown with inflation to the reference date; a fixed one is taken as entered" do
    @plan.update!(inflation_rate: BigDecimal("0.03"))
    travel_to(Date.new(2026, 3, 1)) { @line.update!(annual_amount: 30_000) }
    later = Date.new(2027, 3, 1)

    assert_in_delta 772_500, RetirementPlan.find(@plan.id).projection(as_of: later).fi_number, 0.01

    travel_to(Date.new(2026, 3, 1)) { @line.update!(indexed: false) }
    assert_in_delta 750_000, RetirementPlan.find(@plan.id).projection(as_of: later).fi_number, 0.01
  end

  test "only a change of the seeded line's amount marks it edited" do
    travel_to(AS_OF) do
      @line.update!(name: "Retirement spending", annual_amount: @line.annual_amount)
      assert_not @line.reload.amount_edited?

      manual = @plan.streams.create!(kind: "expense", source: "manual", name: "Travel", annual_amount: 5_000, valued_on: AS_OF)
      manual.update!(annual_amount: 6_000)
      assert_not manual.reload.amount_edited?

      @line.update!(annual_amount: 30_000)
      assert @line.reload.amount_edited?
    end
  end

  private
    def edit_line(**attrs)
      travel_to(AS_OF) { @line.update!(**attrs) }
    end

    def projection_now
      RetirementPlan.find(@plan.id).projection(as_of: AS_OF)
    end
end
