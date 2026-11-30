# frozen_string_literal: true

class AccountStatementFrequenciesController < ApplicationController
  def update
    account = Current.user.accessible_accounts.find(params[:account_id])
    redirect_path = account_path(account, tab: "statements")
    return unless require_account_permission!(account, redirect_path: redirect_path)

    unless AccountStatement.statement_manager?(Current.user)
      redirect_to redirect_path, alert: t("accounts.not_authorized")
      return
    end

    if account.update(statement_frequency: params.require(:account).permit(:statement_frequency)[:statement_frequency])
      redirect_to redirect_path, notice: t(".success")
    else
      redirect_to redirect_path, alert: account.errors.full_messages.to_sentence
    end
  end
end
