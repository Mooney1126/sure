# frozen_string_literal: true

class Api::V1::BudgetsController < Api::V1::BaseController
  include Pagy::Backend
  include Api::V1::BudgetWriting

  before_action :ensure_read_scope, only: %i[index show]
  before_action :ensure_write_scope, :reject_guest_writes!, only: :update
  before_action :set_budget, only: %i[show update]

  def index
    budgets_query = apply_filters(budgets_scope).order(start_date: :desc)
    @per_page = safe_per_page_param

    @pagy, @budgets = pagy(
      budgets_query,
      page: safe_page_param,
      limit: @per_page
    )

    render :index
  end

  def show
    render :show
  end

  # Sets the budget's total planned spending and expected income, as the
  # web's budget setup page does. Each is optional.
  def update
    return unless ensure_budget_editable!(@budget)

    attributes = budget_params.to_h.symbolize_keys.compact
    return render_validation_error("Pass budgeted_spending or expected_income") if attributes.empty?

    @budget.update!(attributes)
    render :show
  rescue Api::V1::BudgetWriting::InvalidParamError => e
    render_validation_error(e.message)
  end

  private

    def set_budget
      raise ActiveRecord::RecordNotFound unless valid_uuid?(params[:id])

      @budget = budgets_scope.find(params[:id])
    end

    def ensure_read_scope
      authorize_scope!(:read)
    end

    def budget_params
      raw = params.fetch(:budget, {})
      raw = {} unless raw.respond_to?(:key?)
      {
        budgeted_spending: amount_param(raw, :budgeted_spending),
        expected_income: amount_param(raw, :expected_income)
      }
    end

    def apply_filters(query)
      query = query.where("budgets.start_date >= ?", parse_date_param(:start_date)) if params[:start_date].present?
      query = query.where("budgets.end_date <= ?", parse_date_param(:end_date)) if params[:end_date].present?
      query
    end

    def budgets_scope
      current_resource_owner.family.budgets
        .where(user_id: visible_owner_ids)
        .includes(:user, budget_categories: :category)
    end

    # nil (the shared household budget) + the caller's own personal budget +
    # any owner who granted the caller a BudgetShare (read-only or
    # read-write; update checks which).
    def visible_owner_ids
      shared_with_me = BudgetShare.where(viewer_id: current_resource_owner.id).pluck(:owner_id)
      [ nil, current_resource_owner.id, *shared_with_me ]
    end
end
