# frozen_string_literal: true

class Settings::PaperlessController < ApplicationController
  layout "settings"

  before_action :require_admin!
  before_action :require_available!
  before_action :set_connection

  def show
    @breadcrumbs = [
      [ t("breadcrumbs.home"), root_path ],
      [ t("breadcrumbs.paperless"), nil ]
    ]
  end

  def update
    @connection.assign_attributes(connection_params)

    if @connection.save
      redirect_to settings_paperless_path, notice: t(".success")
    else
      redirect_to settings_paperless_path, alert: @connection.errors.full_messages.to_sentence
    end
  end

  def test_connection
    check { |discovery| discovery.run }
  end

  def create_fields
    check { |discovery| discovery.create_missing! }
  end

  def destroy
    @connection.destroy if @connection.persisted?
    redirect_to settings_paperless_path, notice: t(".success")
  end

  private
    def require_available!
      raise ActionController::RoutingError, "Not Found" unless PaperlessConnection.available?
    end

    def set_connection
      @connection = Current.family.paperless_connection || Current.family.build_paperless_connection
    end

    def connection_params
      permitted = params.require(:paperless_connection).permit(:base_url, :api_token, :enabled)
      # The token field shows a placeholder, never the token: a blank or
      # untouched field keeps the stored one.
      token = permitted[:api_token].to_s.strip
      if token.blank? || token == @connection.masked_token
        permitted.delete(:api_token)
      else
        permitted[:api_token] = token
      end
      permitted
    end

    def check
      unless @connection.persisted? && @connection.configured?
        redirect_to settings_paperless_path, alert: t("settings.paperless.check.not_configured")
        return
      end

      result = yield @connection.discovery
      @connection.update!(metadata: @connection.metadata.merge(
        "last_check" => { "ok" => result.complete?, "missing" => result.missing_names, "invalid" => result.invalid_names }
      ))

      if result.complete?
        redirect_to settings_paperless_path, notice: t("settings.paperless.check.success")
      else
        redirect_to settings_paperless_path, alert: t("settings.paperless.check.incomplete", names: (result.missing_names + result.invalid_names).to_sentence)
      end
    rescue Paperless::Client::Error => e
      @connection.update!(metadata: @connection.metadata.merge("last_check" => { "ok" => false, "error" => e.message.truncate(300) }))
      redirect_to settings_paperless_path, alert: t("settings.paperless.check.failed", error: e.message.truncate(300))
    end
end
