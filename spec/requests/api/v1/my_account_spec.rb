# frozen_string_literal: true

require "swagger_helper"

RSpec.describe "API V1 My Account", type: :request do
  let(:family) { Family.create!(name: "API Family") }
  let(:user) do
    family.users.create!(
      email_verified_at: Time.current,
      email: "my-account-api@example.com",
      password: "password123"
    )
  end
  let(:api_key) do
    key = ApiKey.generate_secure_key
    ApiKey.create!(user: user, name: "API Docs Key", key: key, scopes: %w[read_write], source: "web")
  end
  let(:"X-Api-Key") { api_key.plain_key }

  let(:account_data) do
    Provider::MetabaseStudentAccount::StudentAccountData.new(
      email:               user.email,
      status:              "active",
      total_financed:      5000.0,
      repayments_received: 1200.0,
      max_amount:          6000.0,
      installments_paid:   4,
      max_installments:    24,
      currency:            "KES"
    )
  end

  before do
    Setting.metabase_url = "https://metabase.example.com"
    Setting.metabase_api_key = "test-metabase-key"
    Setting.metabase_student_question_id = "42"
    allow_any_instance_of(Provider::MetabaseStudentAccount)
      .to receive(:find_by_email).and_return(account_data)
  end

  after do
    Setting.metabase_url = nil
    Setting.metabase_api_key = nil
    Setting.metabase_student_question_id = nil
  end

  path "/api/v1/my_account" do
    get "Show the student's ISA account summary" do
      tags "My Account"
      description "Returns the signed-in user's ISA account summary from the Metabase warehouse. Requires read scope and a verified email."
      security [ { apiKeyAuth: [] } ]
      produces "application/json"

      response "200", "account summary returned" do
        schema type: :object,
          properties: {
            email:               { type: :string },
            status:              { type: :string },
            total_financed:      { type: :number, nullable: true },
            repayments_received: { type: :number, nullable: true },
            max_amount:          { type: :number, nullable: true },
            installments_paid:   { type: :integer, nullable: true },
            max_installments:    { type: :integer, nullable: true },
            currency:            { type: :string }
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

      response "404", "no ISA record for this account" do
        before do
          allow_any_instance_of(Provider::MetabaseStudentAccount)
            .to receive(:find_by_email).and_return(nil)
        end
        schema "$ref" => "#/components/schemas/ErrorResponse"
        run_test!
      end

      response "503", "student account data is not configured" do
        before { Setting.metabase_url = nil }
        schema "$ref" => "#/components/schemas/ErrorResponse"
        run_test!
      end
    end
  end
end
