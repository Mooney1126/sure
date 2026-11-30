# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'API V1 Retirement Plan', type: :request do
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

  let(:plan) { RetirementPlan.create!(user: user, birth_year: 1985, retirement_date: Date.new(2045, 1, 1)) }
  let(:cash) do
    Account.create!(family: family, owner: user, accountable: Depository.new, name: 'Savings', currency: 'USD', balance: 150_000)
  end

  plan_schema = { '$ref' => '#/components/schemas/RetirementPlan' }
  error_schema = { '$ref' => '#/components/schemas/ErrorResponse' }

  path '/api/v1/retirement_plan' do
    get "Show the caller's retirement plan" do
      tags 'Retirement Plan'
      description "The authenticated user's own plan (plans are per user; there is no sharing). Before the first " \
                  'change it is the unsaved defaults, with `persisted: false` and `lock_version: 0`.'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'

      response '200', 'plan shown' do
        schema plan_schema
        before { plan.streams.create!(kind: 'income', name: 'Pension', annual_amount: 12_000, start_year: 2052) }
        run_test!
      end

      response '401', 'missing or invalid credentials' do
        schema error_schema
        let(:'X-Api-Key') { nil }
        run_test!
      end
    end

    patch "Change the caller's retirement plan" do
      tags 'Retirement Plan'
      description 'Sets any of the plan columns and merges client settings key by key (a key set to null is removed). ' \
                  'Creates the plan on the first change, and seeds its streams once from the user\'s spending and loans. ' \
                  '`lock_version` must be the value last read; when the plan has changed since, the response is 409 ' \
                  'with the current plan. Unknown attributes or settings keys are refused (422). Needs read_write. ' \
                  'The client settings method, stocks, rule and floor are also applied to projection_method, ' \
                  'stock_share, withdrawal_strategy and spending_floor unless the same change sets those columns.'
      security [ { apiKeyAuth: [] } ]
      consumes 'application/json'
      produces 'application/json'

      parameter name: :body, in: :body, required: true, schema: {
        type: :object,
        required: %w[retirement_plan lock_version],
        properties: {
          lock_version: { type: :integer },
          retirement_plan: {
            type: :object,
            additionalProperties: false,
            properties: {
              safe_withdrawal_rate: { type: :number },
              expected_annual_return: { type: :number },
              savings_rate: { type: :number, nullable: true },
              retirement_date: { type: :string, format: :date, nullable: true },
              birth_year: { type: :integer, nullable: true },
              end_age: { type: :integer, minimum: 50, maximum: 120 },
              inflation_rate: { type: :number },
              mode: { type: :string, enum: RetirementPlan::MODES },
              return_volatility: { type: :number },
              success_target: { type: :number },
              projection_method: { type: :string, enum: RetirementPlan::PROJECTION_METHODS },
              stock_share: { type: :number, minimum: 0, maximum: 1 },
              annual_fee: { type: :number, minimum: 0, maximum: 0.05 },
              withdrawal_strategy: { type: :string, enum: RetirementPlan::WITHDRAWAL_STRATEGIES },
              spending_floor: { type: :number, minimum: 0, nullable: true },
              custom_returns: { type: :boolean },
              client_settings: {
                type: :object,
                additionalProperties: false,
                properties: {
                  schema_version: { type: :integer },
                  settings: { type: :object, description: 'Keys from RetirementPlanClientSettings.settings; null removes a key' }
                }
              }
            }
          }
        }
      }

      let(:body) do
        {
          lock_version: 0,
          retirement_plan: {
            birth_year: 1985, end_age: 95, safe_withdrawal_rate: 0.035, mode: 'fire',
            projection_method: 'bootstrap', stock_share: 0.7, withdrawal_strategy: 'guardrails', spending_floor: 30_000,
            client_settings: { settings: { stocks: 0.8, rule: 'guardrails', spending_change: { rate: -0.01, from_age: 75 } } }
          }
        }
      end

      response '200', 'plan changed (or created)' do
        schema plan_schema
        run_test!
      end

      response '409', 'lock_version is stale; the current plan is attached' do
        schema '$ref' => '#/components/schemas/RetirementPlanConflict'
        let(:body) { { lock_version: 7, retirement_plan: { end_age: 95 } } }
        run_test!
      end

      response '422', 'invalid value, unknown attribute or unknown settings key' do
        schema error_schema
        let(:body) { { lock_version: 0, retirement_plan: { end_age: 130, client_settings: { settings: { leverage: 2 } } } } }
        run_test!
      end

      response '403', 'read-only key or guest' do
        schema error_schema
        let(:api_key) do
          ApiKey.create!(user: user, name: 'Read Key', key: ApiKey.generate_secure_key, scopes: %w[read], source: 'web')
        end
        run_test!
      end
    end
  end

  path '/api/v1/retirement_plan/projection' do
    get "Compute the caller's retirement figures" do
      tags 'Retirement Plan'
      description "The planner's own figures for today, computed on request and not stored: FI number and progress, " \
                  'the year-by-year path (traditional: to the retirement date; FIRE: to the solved year), the FIRE ' \
                  'solution, milestones, the chance-of-success projection (`outlook`) and the legacy Monte Carlo ' \
                  'summary. Path, milestones, outlook and Monte Carlo are null or empty until the plan has a birth ' \
                  'year (and, for a traditional plan, a retirement date); outlook and Monte Carlo also need a saved ' \
                  'plan. The outlook is cached per input set; prefer it over monte_carlo, which keeps its old ' \
                  'meaning (a log-normal on the effective nominal return) for older clients.'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'
      parameter name: :include, in: :query, required: false, type: :string,
                description: 'Comma-separated costly extras: confident_year, heatmap'

      response '200', 'figures computed' do
        schema '$ref' => '#/components/schemas/RetirementPlanProjection'
        let(:include) { nil }
        before do
          Balance.create!(account: cash, date: Date.current, balance: 150_000, currency: 'USD')
          plan.streams.create!(kind: 'expense', name: 'Living costs', annual_amount: 40_000)
        end
        run_test!
      end

      response '401', 'missing or invalid credentials' do
        schema error_schema
        let(:include) { nil }
        let(:'X-Api-Key') { nil }
        run_test!
      end
    end
  end

  path '/api/v1/retirement_plan/funding_accounts' do
    put 'Replace the accounts that fund the plan' do
      tags 'Retirement Plan'
      description "Replaces the plan's funding accounts. An empty list returns to the default set (the user's cash, " \
                  'investment and crypto accounts). Each id must be a cash, investment or crypto account the user ' \
                  'counts in their finances. Creates the plan if needed. Needs read_write.'
      security [ { apiKeyAuth: [] } ]
      consumes 'application/json'
      produces 'application/json'

      parameter name: :body, in: :body, required: true, schema: {
        type: :object,
        required: %w[account_ids],
        properties: { account_ids: { type: :array, items: { type: :string, format: :uuid } } }
      }

      let(:body) { { account_ids: [ cash.id ] } }

      response '200', 'funding accounts replaced' do
        schema plan_schema
        run_test!
      end

      response '422', 'an account that cannot fund the plan' do
        schema error_schema
        let(:body) { { account_ids: [ SecureRandom.uuid ] } }
        run_test!
      end
    end
  end

  path '/api/v1/retirement_plan/streams' do
    post 'Add a stream to the plan' do
      tags 'Retirement Plan'
      description 'Adds a manual spending, income or one-off stream. Creates the plan if needed. Needs read_write.'
      security [ { apiKeyAuth: [] } ]
      consumes 'application/json'
      produces 'application/json'

      parameter name: :body, in: :body, required: true, schema: {
        type: :object,
        required: %w[stream],
        properties: {
          stream: {
            type: :object,
            required: %w[kind name annual_amount],
            additionalProperties: false,
            properties: {
              kind: { type: :string, enum: RetirementPlan::Stream::KINDS },
              name: { type: :string },
              annual_amount: { type: :number, exclusiveMinimum: 0 },
              currency: { type: :string },
              start_year: { type: :integer, nullable: true },
              end_year: { type: :integer, nullable: true },
              indexed: { type: :boolean },
              valued_on: { type: :string, format: :date },
              account_id: { type: :string, format: :uuid, nullable: true }
            }
          }
        }
      }

      let(:body) { { stream: { kind: 'income', name: 'State pension', annual_amount: 11_500, start_year: 2052 } } }

      response '201', 'stream added' do
        schema '$ref' => '#/components/schemas/RetirementPlanStream'
        run_test!
      end

      response '422', 'invalid stream' do
        schema error_schema
        let(:body) { { stream: { kind: 'windfall', name: '', annual_amount: 0 } } }
        run_test!
      end
    end
  end

  path '/api/v1/retirement_plan/streams/{id}' do
    parameter name: :id, in: :path, type: :string, required: true, description: 'Stream ID'

    let(:stream) { plan.streams.create!(kind: 'expense', name: 'Travel', annual_amount: 5_000) }
    let(:id) { stream.id }

    patch 'Change a stream' do
      tags 'Retirement Plan'
      description 'Changes any of a stream\'s fields (same body as create, every field optional). Needs read_write.'
      security [ { apiKeyAuth: [] } ]
      consumes 'application/json'
      produces 'application/json'

      parameter name: :body, in: :body, required: true, schema: {
        type: :object,
        required: %w[stream],
        properties: { stream: { type: :object } }
      }

      let(:body) { { stream: { annual_amount: 7_500, end_year: 2060 } } }

      response '200', 'stream changed' do
        schema '$ref' => '#/components/schemas/RetirementPlanStream'
        run_test!
      end

      response '404', "not one of the caller's streams" do
        schema error_schema
        let(:id) { SecureRandom.uuid }
        run_test!
      end
    end

    delete 'Delete a stream' do
      tags 'Retirement Plan'
      description 'Deletes a stream, seeded or manual. A deleted seeded stream is not seeded again. Needs read_write.'
      security [ { apiKeyAuth: [] } ]

      response '204', 'stream deleted' do
        run_test!
      end

      response '404', "not one of the caller's streams" do
        let(:id) { SecureRandom.uuid }
        run_test!
      end
    end
  end
end
