# frozen_string_literal: true

require "swagger_helper"

RSpec.describe "API V1 My Account Transactions", type: :request do
  let(:family) { Family.create!(name: "API Family") }
  let(:user) do
    family.users.create!(
      email_verified_at: Time.current,
      email: "my-account-tx-api@example.com",
      password: "password123"
    )
  end
  let(:api_key) do
    key = ApiKey.generate_secure_key
    ApiKey.create!(user: user, name: "API Docs Key", key: key, scopes: %w[read_write], source: "web")
  end
  let(:"X-Api-Key") { api_key.plain_key }

  let(:transaction_data) do
    Provider::MetabaseStudentTransactions::TransactionData.new(
      payment_type: "repayment",
      amount:       100.0,
      currency:     "KES",
      payment_date: "2026-09-01"
    )
  end

  before do
    Setting.metabase_url = "https://metabase.example.com"
    Setting.metabase_api_key = "test-metabase-key"
    Setting.metabase_transactions_question_id = "43"
    allow_any_instance_of(Provider::MetabaseStudentTransactions)
      .to receive(:find_by_email).and_return([ transaction_data ])
  end

  after do
    Setting.metabase_url = nil
    Setting.metabase_api_key = nil
    Setting.metabase_transactions_question_id = nil
  end

  path "/api/v1/my_account_transactions" do
    get "List the student's ISA payment history" do
      tags "My Account"
      description "Returns the signed-in user's ISA payment history from the Metabase warehouse. Requires read scope and a verified email."
      security [ { apiKeyAuth: [] } ]
      produces "application/json"

      response "200", "payment history returned" do
        schema type: :array,
          items: {
            type: :object,
            properties: {
              payment_type: { type: :string },
              amount:       { type: :number },
              currency:     { type: :string },
              payment_date: { type: :string }
            }
          }
        run_test!
      end

      response "401", "authentication required" do
        let(:"X-Api-Key") { "invalid-api-key" }
        schema "$ref" => "#/components/schemas/ErrorResponse"
        run_test!
      end

      response "403", "email verification required" do
        before { user.update!(email_verified_at: nil) }
        schema "$ref" => "#/components/schemas/ErrorResponse"
        run_test!
      end

      response "503", "student transaction data is not configured" do
        before { Setting.metabase_url = nil }
        schema "$ref" => "#/components/schemas/ErrorResponse"
        run_test!
      end
    end
  end
end
