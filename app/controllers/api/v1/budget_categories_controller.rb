# frozen_string_literal: true

class Api::V1::BudgetCategoriesController < Api::V1::BaseController
  include Pagy::Backend
  include Api::V1::BudgetWriting

  before_action :ensure_read_scope, only: %i[index show]
  before_action :ensure_write_scope, :reject_guest_writes!, only: :update
  before_action :refresh_rollover_chains, only: %i[index show]
  before_action :set_budget_category, only: %i[show update]

  def index
    budget_categories_query = apply_filters(budget_categories_scope)
      .order("budgets.start_date DESC", "categories.name ASC")
    @per_page = safe_per_page_param

    @pagy, @budget_categories = pagy(
      budget_categories_query,
      page: safe_page_param,
      limit: @per_page
    )

    render :index
  end

  def show
    render :show
  end

  # Sets a category's allocation and rollover choice, as the web's budget
  # page does: a subcategory's change moves its parent's allocation, and the
  # rollover chain is recomputed.
  def update
    budget = @budget_category.budget
    return unless ensure_budget_editable!(budget)

    budgeted_spending = amount_param(budget_category_params, :budgeted_spending)
    rollover_enabled = rollover_enabled_param
    if budgeted_spending.nil? && rollover_enabled.nil?
      return render_validation_error("Pass budgeted_spending or rollover_enabled")
    end

    BudgetCategory.transaction do
      unless rollover_enabled.nil?
        @budget_category.update!(rollover_enabled: rollover_enabled)
        @budget_category.propagate_rollover_choice_forward!
      end
      @budget_category.update_budgeted_spending!(budgeted_spending) unless budgeted_spending.nil?
    end

    Budget::RolloverCalculator.new(family: budget.family, user: budget.user).recompute!
    @budget_category.reload
    render :show
  rescue Api::V1::BudgetWriting::InvalidParamError => e
    render_validation_error(e.message)
  end

  private

    def set_budget_category
      raise ActiveRecord::RecordNotFound unless valid_uuid?(params[:id])

      @budget_category = budget_categories_scope.find(params[:id])
    end

    def ensure_read_scope
      authorize_scope!(:read)
    end

    def budget_category_params
      raw = params.fetch(:budget_category, {})
      raw.respond_to?(:key?) ? raw : {}
    end

    def rollover_enabled_param
      return nil unless budget_category_params.key?(:rollover_enabled)

      value = budget_category_params[:rollover_enabled]
      return value if value == true || value == false

      casted = ActiveModel::Type::Boolean.new.cast(value)
      raise Api::V1::BudgetWriting::InvalidParamError, "rollover_enabled must be true or false" if casted.nil? || !%w[true false 1 0].include?(value.to_s)

      casted
    end

    # `rolled_over_amount` is materialized, and the web pages that show it
    # recompute on the way in — every one of them goes through
    # Budget.find_or_bootstrap. This endpoint reads the column straight, so
    # without this it is the one surface that can serve a carry left stale by
    # a sync or a recategorisation touching an earlier month.
    #
    # A read that writes is a smell, but the alternative is recomputing on
    # every transaction change, which is the cost this design deliberately
    # refused: the chain is walked per family, and for a family that never
    # turned rollover on the calculator's leading EXISTS makes it one query
    # that writes nothing. Same bargain the budget page already makes, applied
    # to the surface that was missed.
    def refresh_rollover_chains
      visible_owner_ids.each do |owner_id|
        Budget::RolloverCalculator.new(
          family: current_resource_owner.family,
          user: owner_id && User.find_by(id: owner_id)
        ).recompute!
      end
    end

    def budget_categories_scope
      BudgetCategory
        .joins(:budget, :category)
        .where(budgets: { family_id: current_resource_owner.family_id, user_id: visible_owner_ids })
        .includes({ budget: { budget_categories: { category: :parent } } }, category: :parent)
    end

    def visible_owner_ids
      shared_with_me = BudgetShare.where(viewer_id: current_resource_owner.id).pluck(:owner_id)
      [ nil, current_resource_owner.id, *shared_with_me ]
    end

    def apply_filters(query)
      if params[:budget_id].present?
        raise InvalidFilterError, "budget_id must be a valid UUID" unless valid_uuid?(params[:budget_id])

        query = query.where(budget_id: params[:budget_id])
      end

      if params[:category_id].present?
        raise InvalidFilterError, "category_id must be a valid UUID" unless valid_uuid?(params[:category_id])

        query = query.where(category_id: params[:category_id])
      end

      query = query.where("budgets.start_date >= ?", parse_date_param(:start_date)) if params[:start_date].present?
      query = query.where("budgets.end_date <= ?", parse_date_param(:end_date)) if params[:end_date].present?
      query
    end
end
