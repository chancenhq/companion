# frozen_string_literal: true

require "test_helper"

class Api::V1::MyAccountControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)

    Setting.metabase_url = "https://metabase.example.com"
    Setting.metabase_api_key = "test-metabase-key"
    Setting.metabase_student_question_id = "42"
  end

  teardown do
    Setting.metabase_url = nil
    Setting.metabase_api_key = nil
    Setting.metabase_student_question_id = nil
  end

  test "requires authentication" do
    get "/api/v1/my_account"

    assert_response :unauthorized
  end

  test "unverified users cannot retrieve account data" do
    @user.update!(email_verified_at: nil)
    Provider::MetabaseStudentAccount.any_instance.expects(:find_by_email).never

    get "/api/v1/my_account", headers: api_headers(read_key_for(@user))

    assert_response :forbidden
    assert_equal "email_verification_required", response.parsed_body["error"]
  end

  test "returns the student's ISA account summary" do
    account = Provider::MetabaseStudentAccount::StudentAccountData.new(
      email:               @user.email,
      status:              "active",
      total_financed:      5000.0,
      repayments_received: 1200.0,
      max_amount:          6000.0,
      installments_paid:   4,
      max_installments:    24,
      currency:            "KES"
    )
    Provider::MetabaseStudentAccount.any_instance.expects(:find_by_email).with(@user.email).returns(account)

    get "/api/v1/my_account", headers: api_headers(read_key_for(@user))

    assert_response :ok
    body = JSON.parse(response.body)
    assert_equal @user.email, body["email"]
    assert_equal "active", body["status"]
    assert_equal 5000.0, body["total_financed"]
    assert_equal "KES", body["currency"]
  end

  test "returns 404 when no ISA record matches the account" do
    Provider::MetabaseStudentAccount.any_instance.expects(:find_by_email).with(@user.email).returns(nil)

    get "/api/v1/my_account", headers: api_headers(read_key_for(@user))

    assert_response :not_found
    assert_equal "not_found", JSON.parse(response.body)["error"]
  end

  test "returns 503 when student account data is not configured" do
    Setting.metabase_url = nil
    Provider::MetabaseStudentAccount.any_instance.expects(:find_by_email).never

    get "/api/v1/my_account", headers: api_headers(read_key_for(@user))

    assert_response :service_unavailable
    assert_equal "service_unavailable", JSON.parse(response.body)["error"]
  end

  test "returns 502 when the Metabase provider fails" do
    Provider::MetabaseStudentAccount.any_instance
      .expects(:find_by_email)
      .raises(Provider::MetabaseStudentAccount::Error, "boom")

    get "/api/v1/my_account", headers: api_headers(read_key_for(@user))

    assert_response :bad_gateway
    assert_equal "upstream_error", JSON.parse(response.body)["error"]
  end

  private

    def read_key_for(user)
      user.api_keys.active.destroy_all
      ApiKey.create!(
        user: user,
        name: "Test Read Key",
        scopes: [ "read" ],
        source: "web",
        display_key: "test_read_#{SecureRandom.hex(8)}"
      )
    end

    def api_headers(api_key)
      { "X-Api-Key" => api_key.display_key }
    end
end
