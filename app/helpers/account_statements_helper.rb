# frozen_string_literal: true

module AccountStatementsHelper
  ACCOUNT_STATEMENT_BALANCE_FIELDS = %w[opening_balance closing_balance].freeze

  def account_statement_status_badge(statement)
    case statement.review_status
    when "linked"
      render("shared/badge", color: "success") { t("account_statements.status.linked") }
    when "rejected"
      render("shared/badge", color: "warning") { t("account_statements.status.rejected") }
    else
      render("shared/badge") { t("account_statements.status.unmatched") }
    end
  end

  def account_statement_coverage_classes(status)
    case status.to_s
    when "not_expected"
      "bg-container-inset text-subdued ring-alpha-black-25"
    when "covered"
      "bg-success/10 text-success ring-success/20"
    when "due"
      "bg-info/10 text-info ring-info/20"
    when "duplicate", "ambiguous"
      "bg-warning/10 text-warning ring-warning/20"
    when "mismatched"
      "bg-destructive/10 text-destructive ring-destructive/20"
    else
      "bg-gray-tint-5 text-secondary ring-alpha-black-50"
    end
  end

  def account_statement_period(statement)
    if statement.period_start_on.present? && statement.period_end_on.present?
      "#{format_date(statement.period_start_on)} - #{format_date(statement.period_end_on)}"
    else
      t("account_statements.period.unknown")
    end
  end

  def account_statement_coverage_label(month)
    case month.frequency
    when "quarterly"
      t("account_statements.coverage.quarter_label", quarter: ((month.date.month - 1) / 3) + 1, year: month.date.year)
    when "semiannual"
      t("account_statements.coverage.half_label", half: month.date.month <= 6 ? 1 : 2, year: month.date.year)
    when "annual"
      month.date.year.to_s
    else
      account_statement_month_label(month.date)
    end
  end

  def account_statement_coverage_grid_classes(coverage)
    case coverage.frequency
    when "quarterly" then "grid-cols-2 sm:grid-cols-4"
    when "semiannual" then "grid-cols-2"
    when "annual" then "grid-cols-1"
    else "grid-cols-2 sm:grid-cols-3 lg:grid-cols-6"
    end
  end

  def account_statement_frequency_options(account, coverage)
    Account::STATEMENT_FREQUENCIES.map do |frequency|
      label = t("account_statements.frequency.#{frequency}")
      label = t("account_statements.frequency.auto_with_value", value: t("account_statements.frequency.#{coverage.frequency}")) if frequency == "auto" && account.statement_frequency == "auto"
      [ label, frequency ]
    end
  end

  def account_statement_month_label(date)
    l(date, format: "%b %Y")
  end

  def account_statement_coverage_range(coverage)
    t(
      "account_statements.account_tab.coverage_range",
      start: account_statement_month_label(coverage.expected_start_month),
      end: account_statement_month_label(coverage.expected_end_month)
    )
  end

  def account_statement_reconciliation_label(check)
    key = check[:key] if check.respond_to?(:key?) && check.key?(:key)
    key ||= check["key"] if check.respond_to?(:key?) && check.key?("key")
    fallback = t("account_statements.reconciliation.checks.unknown_check")
    return fallback if key.blank?

    t(
      "account_statements.reconciliation.checks.#{key}",
      default: fallback
    )
  end

  def account_statement_balance_label(statement, field)
    return t("account_statements.balance.unknown") unless field.to_s.in?(ACCOUNT_STATEMENT_BALANCE_FIELDS)

    money = statement.public_send("#{field}_money")
    money ? money.format : t("account_statements.balance.unknown")
  end

  def account_statement_currency_options(statement)
    currency_picker_options_for_family(Current.family, extra: [ statement.currency ]).map do |code|
      currency = Money::Currency.new(code)
      [ "#{currency.name} (#{currency.iso_code})", currency.iso_code ]
    end
  end

  # Where the statement's file opens, or nil when there is none to open.
  def account_statement_file_path(statement, disposition: "inline")
    return nil unless statement.file_available?

    file_account_statement_path(statement, disposition: disposition)
  end

  def account_statement_source_badge(statement)
    if statement.paperless_missing_at.present?
      render("shared/badge", color: "warning") { t("account_statements.source.paperless_missing") }
    elsif statement.paperless_document_id.present?
      render("shared/badge") { t("account_statements.source.paperless") }
    elsif statement.paperless_push_failed?
      render("shared/badge", color: "error") { t("account_statements.source.push_failed") }
    elsif statement.paperless_push_pending? || statement.paperless_push_queued?
      render("shared/badge") { t("account_statements.source.push_pending") }
    end
  end

  def account_statement_file_icon(statement)
    if statement.pdf?
      "file-text"
    elsif statement.xlsx?
      "sheet"
    else
      "file-spreadsheet"
    end
  end
end
