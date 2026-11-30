# The figures the retirement planner computes for a plan, gathered for one
# reference date: the simple FIRE figures, the year-by-year path, the FIRE
# solution, the milestones, the chance-of-success projection and, on
# request, the legacy Monte Carlo run.
#
# Read-only and computed on each call; nothing here is stored. The path
# follows the plan's mode as the planner's milestones expect: a traditional
# plan retires on its date, a FIRE plan in the year the solver finds (or at
# the end age when no year lasts, as the Monte Carlo run does).
class RetirementPlan::Report
  attr_reader :plan, :as_of

  def initialize(plan, as_of:)
    @plan = plan
    @as_of = as_of
  end

  def projection
    @projection ||= plan.projection(as_of: as_of)
  end

  def solution
    return @solution if defined?(@solution)

    @solution = plan.solve(as_of: as_of)
  end

  def simulation
    return @simulation if defined?(@simulation)

    @simulation = plan.simulation(as_of: as_of, retirement_year: path_retirement_year)
  end

  def milestones
    @milestones ||= plan.milestones(as_of: as_of, simulation: simulation)
  end

  # Nil while the plan cannot be simulated, and for an unsaved plan, whose
  # seed is its id. The confident-year search runs a full simulation per
  # candidate year and the heatmap 25 more, so both are opt-in.
  def monte_carlo(confident_year: false, heatmap: false)
    run = plan.monte_carlo(as_of: as_of)
    return nil if run.nil?

    {
      retirement_year: run.retirement_year,
      paths: run.paths,
      volatility: run.volatility,
      success_target: plan.success_target,
      success_rate: run.success_rate,
      stress_success_rate: run.stress_success_rate,
      percentiles: run.percentiles,
      confident_year: (run.confident_year(plan.success_target) if confident_year),
      heatmap: (run.heatmap if heatmap)
    }
  end

  # The chance-of-success result (RetirementPlan#outlook_result), cached.
  # Nil for an unsaved plan and while the plan cannot be run.
  def outlook
    return nil unless plan.persisted?

    RetirementPlan::OutlookCache.fetch(plan, as_of: as_of)
  end

  def unconverted_account_count
    plan.unconverted_account_count(as_of: as_of)
  end

  def unconverted_stream_count
    plan.unconverted_stream_count(as_of: as_of)
  end

  private
    def path_retirement_year
      return plan.retirement_date&.year unless plan.mode == "fire"
      return nil if solution.nil?

      solution.retirement_year || (plan.birth_year + plan.end_age)
    end
end
