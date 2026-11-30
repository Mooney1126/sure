# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'API V1 Capabilities', type: :request do
  let(:family) do
    Family.create!(
      name: 'API Family',
      currency: 'USD',
      locale: 'en',
      date_format: '%m-%d-%Y'
    )
  end

  let(:user) do
    family.users.create!(
      email: 'api-user@example.com',
      password: 'password123',
      password_confirmation: 'password123'
    )
  end

  let(:api_key) do
    key = ApiKey.generate_secure_key
    ApiKey.create!(
      user: user,
      name: 'API Docs Key',
      key: key,
      scopes: %w[read_write],
      source: 'web'
    )
  end

  let(:'X-Api-Key') { api_key.plain_key }

  path '/api/v1/capabilities' do
    get 'List the API features this server has' do
      tags 'Capabilities'
      description 'Feature flags for API behaviour beyond what the version implies, so a client can send a change only ' \
                  'when the server takes it. A server without this endpoint (404) has none of them.'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'

      response '200', 'features listed' do
        schema type: :object,
               required: %w[features],
               properties: {
                 features: {
                   type: :array,
                   items: { type: :string, enum: Api::V1::CapabilitiesController::FEATURES }
                 }
               }
        run_test!
      end

      response '401', 'missing or invalid credentials' do
        let(:'X-Api-Key') { nil }
        run_test!
      end
    end
  end
end
