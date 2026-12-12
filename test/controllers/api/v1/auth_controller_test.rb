require "test_helper"

class Api::V1::AuthControllerTest < ActionDispatch::IntegrationTest
  setup do
    # Clean up any existing invite codes
    InviteCode.destroy_all
    AuthConfig.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", issuer: "https://test.example.com" },
      { name: "google_oauth2", strategy: "google_oauth2" }
    ])
    @device_info = {
      device_id: "test-device-123",
      device_name: "Test iPhone",
      device_type: "ios",
      os_version: "17.0",
      app_version: "1.0.0"
    }

    # Ensure the shared OAuth application exists
    @shared_app = Doorkeeper::Application.find_or_create_by!(name: "Sure Mobile") do |app|
      app.redirect_uri = "sureapp://oauth/callback"
      app.scopes = "read read_write"
      app.confidential = false
    end
    @shared_app.update!(scopes: "read read_write")

    # Clear the memoized class variable so it picks up the test record
    MobileDevice.instance_variable_set(:@shared_oauth_application, nil)

    # Use a real cache store for SSO linking tests (test env uses :null_store by default)
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    @original_onboarding_state = Setting.onboarding_state
    @original_invite_only_default_family_id = Setting.invite_only_default_family_id
  end

  teardown do
    Setting.onboarding_state = @original_onboarding_state unless @original_onboarding_state.nil?
    Setting.invite_only_default_family_id = @original_invite_only_default_family_id
    Rails.cache = @original_cache if @original_cache
  end

  test "should signup new user and return OAuth tokens" do
    assert_difference("User.count", 1) do
      assert_difference("MobileDevice.count", 1) do
        assert_no_difference("Doorkeeper::Application.count") do
          assert_difference("Doorkeeper::AccessToken.count", 1) do
            post "/api/v1/auth/signup", params: {
              user: {
                email: "newuser@example.com",
                password: "SecurePass123!",
                first_name: "New",
                last_name: "User"
              },
              device: @device_info
            }
          end
        end
      end
    end

    assert_response :created
    response_data = JSON.parse(response.body)

    assert response_data["user"]["id"].present?
    assert_equal "newuser@example.com", response_data["user"]["email"]
    assert_equal "New", response_data["user"]["first_name"]
    assert_equal "User", response_data["user"]["last_name"]
    new_user = User.find(response_data["user"]["id"])
    assert_equal new_user.ui_layout, response_data["user"]["ui_layout"]
    assert_equal new_user.ai_enabled?, response_data["user"]["ai_enabled"]

    # OAuth token assertions
    assert response_data["access_token"].present?
    assert response_data["refresh_token"].present?
    assert_equal "Bearer", response_data["token_type"]
    assert_equal 2592000, response_data["expires_in"] # 30 days
    assert response_data["created_at"].present?

    # Verify the device was created
    created_user = User.find(response_data["user"]["id"])
    device = created_user.mobile_devices.first
    assert_equal @device_info[:device_id], device.device_id
    assert_equal @device_info[:device_name], device.device_name
    assert_equal @device_info[:device_type], device.device_type
  end

  # RegistrationsController refuses to register when the instance is closed.
  # The API creates the same account and did not check.
  test "signup is refused when the instance is closed to registration" do
    Setting.stubs(:onboarding_state).returns("closed")

    assert_no_difference("User.count") do
      post "/api/v1/auth/signup", params: {
        user: { email: "closed@example.com", password: "Password1!", password_confirmation: "Password1!" },
        device: @device_info
      }
    end

    assert_response :forbidden
  end

  test "should not signup without device info" do
    assert_no_difference("User.count") do
      post "/api/v1/auth/signup", params: {
        user: {
          email: "newuser@example.com",
          password: "SecurePass123!",
          first_name: "New",
          last_name: "User"
        }
      }
    end

    assert_response :bad_request
    response_data = JSON.parse(response.body)
    assert_equal "Device information is required", response_data["error"]
  end

  test "should reject signup with invalid device_type before committing any state" do
    # Pre-validation catches bad device_type and returns 400 without creating
    # user/family/device/token. Guards against a partial-commit state where the
    # account exists but the mobile session handoff fails.
    assert_no_difference([ "User.count", "MobileDevice.count", "Doorkeeper::AccessToken.count" ]) do
      post "/api/v1/auth/signup", params: {
        user: {
          email: "newuser@example.com",
          password: "SecurePass123!",
          first_name: "New",
          last_name: "User"
        },
        device: @device_info.merge(device_type: "windows") # not in allowlist
      }
    end

    assert_response :bad_request
  end

  test "should return bad request when signup payload has no user key" do
    assert_no_difference([ "User.count", "MobileDevice.count", "Doorkeeper::AccessToken.count" ]) do
      post "/api/v1/auth/signup", params: {
        email: "newuser@example.com",
        password: "SecurePass123!",
        device: @device_info
      }, as: :json
    end

    assert_response :bad_request
    assert_equal "bad_request", JSON.parse(response.body)["error"]
  end

  test "should not signup with invalid password" do
    assert_no_difference("User.count") do
      post "/api/v1/auth/signup", params: {
        user: {
          email: "newuser@example.com",
          password: "weak",
          first_name: "New",
          last_name: "User"
        },
        device: @device_info
      }
    end

    assert_response :unprocessable_entity
    response_data = JSON.parse(response.body)
    assert response_data["errors"].include?("Password must be at least 8 characters")
  end

  test "should not signup with duplicate email" do
    existing_user = users(:family_admin)

    assert_no_difference("User.count") do
      post "/api/v1/auth/signup", params: {
        user: {
          email: existing_user.email,
          password: "SecurePass123!",
          first_name: "Duplicate",
          last_name: "User"
        },
        device: @device_info
      }
    end

    assert_response :unprocessable_entity
  end

  test "should create user with admin role and family" do
    post "/api/v1/auth/signup", params: {
      user: {
        email: "newuser@example.com",
        password: "SecurePass123!",
        first_name: "New",
        last_name: "User"
      },
      device: @device_info
    }

    assert_response :created
    response_data = JSON.parse(response.body)

    new_user = User.find(response_data["user"]["id"])
    assert_equal "admin", new_user.role
    assert new_user.family.present?
  end

  INVITE_ONLY_MESSAGE = "Sign-up is by invitation only. Use the email address you gave Chancen."

  test "signup without an invitation is rejected under invite_only" do
    with_self_hosting do
      Setting.onboarding_state = "invite_only"
      Setting.invite_only_default_family_id = SecureRandom.uuid

      assert_no_difference([ "User.count", "Family.count" ]) do
        post "/api/v1/auth/signup", params: {
          user: {
            email: "staledefault@example.com",
            password: "SecurePass123!",
            first_name: "Stale",
            last_name: "Default"
          },
          device: @device_info
        }
      end

      assert_response :forbidden
      assert_equal INVITE_ONLY_MESSAGE, JSON.parse(response.body)["error"]
    end
  end

  test "signup with a generic invite code is rejected under invite_only" do
    invite_code = InviteCode.create!
    Setting.onboarding_state = "invite_only"

    assert_no_difference([ "User.count", "Family.count", "InviteCode.count" ]) do
      post "/api/v1/auth/signup", params: {
        user: {
          email: "codeonly@example.com",
          password: "SecurePass123!",
          first_name: "Code",
          last_name: "Only"
        },
        device: @device_info,
        invite_code: invite_code.token
      }
    end

    assert_response :forbidden
    assert_equal INVITE_ONLY_MESSAGE, JSON.parse(response.body)["error"]
  end

  test "signup does not join the invite-only default family without an invitation" do
    default_family = families(:empty)
    Setting.onboarding_state = "invite_only"
    Setting.invite_only_default_family_id = default_family.id.to_s

    assert_no_difference([ "User.count", "Family.count" ]) do
      post "/api/v1/auth/signup", params: {
        user: {
          email: "defaultfamily@example.com",
          password: "SecurePass123!",
          first_name: "Default",
          last_name: "Family"
        },
        device: @device_info
      }
    end

    assert_response :forbidden
    assert_equal INVITE_ONLY_MESSAGE, JSON.parse(response.body)["error"]
  end

  test "signup is rejected when onboarding is closed, even with an invitation token" do
    invitation = invitations(:two)
    Setting.onboarding_state = "closed"

    assert_no_difference("User.count") do
      post "/api/v1/auth/signup", params: {
        user: {
          email: invitation.email,
          password: "SecurePass123!",
          first_name: "Closed",
          last_name: "Signup",
          invitation: invitation.token
        },
        device: @device_info
      }
    end

    assert_response :forbidden
    assert_equal "Signups are currently closed.", JSON.parse(response.body)["error"]
    assert_nil invitation.reload.accepted_at
  end

  test "signup accepts pending invitation before invite-only default family" do
    default_family = families(:empty)
    invitation = invitations(:two)
    Setting.onboarding_state = "invite_only"
    Setting.invite_only_default_family_id = default_family.id.to_s

    assert_no_difference("Family.count") do
      post "/api/v1/auth/signup", params: {
        user: {
          email: "ignored@example.com",
          password: "SecurePass123!",
          first_name: "Invited",
          last_name: "User",
          invitation: invitation.token
        },
        device: @device_info
      }
    end

    assert_response :created
    user = User.find_by!(email: invitation.email)
    assert_equal invitation.family, user.family
    assert_equal invitation.role, user.role
    assert_not_nil invitation.reload.accepted_at
  end

  test "signup applies invitation country_code to user" do
    invitation = invitations(:two)
    invitation.update_column(:country_code, "RW")

    post "/api/v1/auth/signup", params: {
      user: {
        email: invitation.email,
        password: "SecurePass123!",
        first_name: "Test",
        last_name: "User",
        invitation: invitation.token
      },
      device: @device_info
    }

    assert_response :created
    user = User.find_by!(email: invitation.email)
    assert_equal "RW", user.country_code
    assert_not user.requires_country_confirmation?
  end

  test "should require invite code when enabled" do
    # Mock invite code requirement
    Api::V1::AuthController.any_instance.stubs(:invite_code_required?).returns(true)

    assert_no_difference("User.count") do
      post "/api/v1/auth/signup", params: {
        user: {
          email: "newuser@example.com",
          password: "SecurePass123!",
          first_name: "New",
          last_name: "User"
        },
        device: @device_info
      }
    end

    assert_response :forbidden
    response_data = JSON.parse(response.body)
    assert_equal "Invite code is required", response_data["error"]
  end

  test "should signup with valid invite code when required" do
    # Create a valid invite code
    invite_code = InviteCode.create!

    # Mock invite code requirement
    Api::V1::AuthController.any_instance.stubs(:invite_code_required?).returns(true)

    assert_difference("User.count", 1) do
      assert_difference("InviteCode.count", -1) do
        post "/api/v1/auth/signup", params: {
          user: {
            email: "newuser@example.com",
            password: "SecurePass123!",
            first_name: "New",
            last_name: "User"
          },
          device: @device_info,
          invite_code: invite_code.token
        }
      end
    end

    assert_response :created
  end

  test "should reject invalid invite code" do
    # Mock invite code requirement
    Api::V1::AuthController.any_instance.stubs(:invite_code_required?).returns(false)

    assert_no_difference("User.count") do
      post "/api/v1/auth/signup", params: {
        user: {
          email: "newuser@example.com",
          password: "SecurePass123!",
          first_name: "New",
          last_name: "User"
        },
        device: @device_info,
        invite_code: "invalid_code"
      }
    end

    assert_response :forbidden
    response_data = JSON.parse(response.body)
    assert_equal "Invalid invite code", response_data["error"]
  end

  test "should login existing user and return OAuth tokens" do
    user = users(:family_admin)
    password = user_password_test

    # Ensure user has no mobile devices
    user.mobile_devices.destroy_all

    assert_difference("MobileDevice.count", 1) do
      assert_difference("Doorkeeper::AccessToken.count", 1) do
        post "/api/v1/auth/login", params: {
          email: user.email,
          password: password,
          device: @device_info
        }
      end
    end

    assert_response :success
    response_data = JSON.parse(response.body)

    assert_equal user.id.to_s, response_data["user"]["id"]
    assert_equal user.email, response_data["user"]["email"]
    assert_equal user.ui_layout, response_data["user"]["ui_layout"]
    assert_equal user.ai_enabled?, response_data["user"]["ai_enabled"]

    # OAuth token assertions
    assert response_data["access_token"].present?
    assert response_data["refresh_token"].present?
    assert_equal "Bearer", response_data["token_type"]
    assert_equal 2592000, response_data["expires_in"] # 30 days

    # Verify the device
    device = user.mobile_devices.where(device_id: @device_info[:device_id]).first
    assert device.present?
    assert device.active?
  end

  test "should login a user whose email row is still legacy plaintext" do
    user = users(:family_admin)
    email = store_legacy_plaintext_email(user)

    post "/api/v1/auth/login", params: {
      email: email,
      password: user_password_test,
      device: @device_info
    }

    assert_response :success
    assert_equal user.id.to_s, JSON.parse(response.body)["user"]["id"]
  end

  # SessionsController refuses local sign-in when SSO-only mode is on, with a
  # single exception for a super-admin when the emergency override is enabled.
  # The API mints the same credentials and enforced neither.
  test "login is refused when local login is disabled" do
    AuthConfig.stubs(:local_login_enabled?).returns(false)
    AuthConfig.stubs(:local_admin_override_enabled?).returns(false)
    user = users(:family_admin)

    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/login", params: {
        email: user.email, password: user_password_test, device: @device_info
      }
    end

    assert_response :forbidden
  end

  test "login allows a super admin through the emergency override" do
    AuthConfig.stubs(:local_login_enabled?).returns(false)
    AuthConfig.stubs(:local_admin_override_enabled?).returns(true)
    user = users(:family_admin)
    user.update!(role: :super_admin)
    user.mobile_devices.destroy_all

    post "/api/v1/auth/login", params: {
      email: user.email, password: user_password_test, device: @device_info
    }

    assert_response :success
  end

  test "login refuses a non super admin even with the emergency override on" do
    AuthConfig.stubs(:local_login_enabled?).returns(false)
    AuthConfig.stubs(:local_admin_override_enabled?).returns(true)
    user = users(:family_member)

    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/login", params: {
        email: user.email, password: user_password_test, device: @device_info
      }
    end

    assert_response :forbidden
  end

  test "login refuses a deactivated user" do
    user = users(:family_admin)
    user.update_column(:active, false)

    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/login", params: {
        email: user.email, password: user_password_test, device: @device_info
      }
    end

    assert_response :unauthorized
  end

  test "should require MFA when enabled" do
    user = users(:family_admin)
    password = user_password_test

    # Enable MFA for user
    user.setup_mfa!
    user.enable_mfa!

    post "/api/v1/auth/login", params: {
      email: user.email,
      password: password,
      device: @device_info
    }

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "Two-factor authentication required", response_data["error"]
    assert response_data["mfa_required"]
  end

  test "should not issue a token when the password changes during login" do
    user = users(:family_admin)
    user.mobile_devices.destroy_all
    device = user.mobile_devices.create!(@device_info)

    # The password changes after the login checked it but before the token is minted.
    MobileDevice.stubs(:upsert_device!).with do |*|
      User.find(user.id).update!(password: "NewSecure1!pass", password_confirmation: "NewSecure1!pass")
      true
    end.returns(device)

    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/login", params: {
        email: user.email,
        password: user_password_test,
        device: @device_info
      }
    end

    assert_response :unauthorized
    assert_equal "Invalid email or password", JSON.parse(response.body)["error"]
  end

  test "should not issue a token when the password changes before the login reloads the user" do
    user = users(:family_admin)
    user.mobile_devices.destroy_all

    # The password changes right after the login checked it; the reload then sees the new digest.
    Api::V1::AuthController.any_instance.stubs(:user_reloadable_and_active?).with do |reloaded_user|
      User.find(reloaded_user.id).update!(password: "NewSecure1!pass", password_confirmation: "NewSecure1!pass")
      reloaded_user.reload
      true
    end.returns(true)

    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/login", params: {
        email: user.email,
        password: user_password_test,
        device: @device_info
      }
    end

    assert_response :unauthorized
    assert_equal "Invalid email or password", JSON.parse(response.body)["error"]
  end

  test "should login with valid MFA code" do
    user = users(:family_admin)
    password = user_password_test

    # Enable MFA for user
    user.setup_mfa!
    user.enable_mfa!
    totp = ROTP::TOTP.new(user.otp_secret)

    assert_difference("Doorkeeper::AccessToken.count", 1) do
      post "/api/v1/auth/login", params: {
        email: user.email,
        password: password,
        otp_code: totp.now,
        device: @device_info
      }
    end

    assert_response :success
    response_data = JSON.parse(response.body)
    assert response_data["access_token"].present?
  end

  test "should revoke existing tokens for same device on login" do
    user = users(:family_admin)
    password = user_password_test

    # Create an existing device and token
    device = user.mobile_devices.create!(@device_info)
    existing_token = Doorkeeper::AccessToken.create!(
      application: @shared_app,
      resource_owner_id: user.id,
      mobile_device_id: device.id,
      expires_in: 30.days.to_i,
      scopes: "read_write"
    )

    assert existing_token.accessible?

    post "/api/v1/auth/login", params: {
      email: user.email,
      password: password,
      device: @device_info
    }

    assert_response :success

    # Check that old token was revoked
    existing_token.reload
    assert existing_token.revoked?
  end

  test "should not login a deactivated user even with correct password" do
    user = users(:family_admin)
    user.update_column(:active, false)

    assert_no_difference([ "MobileDevice.count", "Doorkeeper::AccessToken.count" ]) do
      post "/api/v1/auth/login", params: {
        email: user.email,
        password: user_password_test,
        device: @device_info
      }
    end

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "This account has been deactivated. Please contact an administrator.", response_data["error"]
  end

  test "should not login a user deactivated between the initial check and token issuance" do
    user = users(:family_admin)

    # Simulate deactivation landing after the early active? check but before
    # the token is actually minted — device validation runs in that window
    # in the real flow, so hook the deactivation there.
    Api::V1::AuthController.any_instance.stubs(:valid_device_info?).with do
      user.update_column(:active, false)
      true
    end.returns(true)

    assert_no_difference([ "MobileDevice.count", "Doorkeeper::AccessToken.count" ]) do
      post "/api/v1/auth/login", params: {
        email: user.email,
        password: user_password_test,
        device: @device_info
      }
    end

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "This account has been deactivated. Please contact an administrator.", response_data["error"]
  end

  test "should not login a user deactivated between device upsert and token issuance" do
    user = users(:family_admin)
    # Pre-create the real device so the stub below can return it as-is —
    # this isolates the test to the gap between upsert_device! and
    # issue_token!, not the earlier device-creation step.
    device = MobileDevice.upsert_device!(user, @device_info)

    MobileDevice.stubs(:upsert_device!).with do |*_args|
      user.update_column(:active, false)
      true
    end.returns(device)

    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/login", params: {
        email: user.email,
        password: user_password_test,
        device: @device_info
      }
    end

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "This account has been deactivated. Please contact an administrator.", response_data["error"]
  end

  test "should not login with invalid password" do
    user = users(:family_admin)

    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/login", params: {
        email: user.email,
        password: "wrong_password",
        device: @device_info
      }
    end

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "Invalid email or password", response_data["error"]
  end

  test "should not login with non-existent email" do
    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/login", params: {
        email: "nonexistent@example.com",
        password: user_password_test,
        device: @device_info
      }
    end

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "Invalid email or password", response_data["error"]
  end

  test "login with a non-existent email still hashes the password" do
    # Same cost as a wrong password, so response time does not reveal
    # whether the email is registered.
    digest = BCrypt::Password.create(user_password_test, cost: BCrypt::Engine::MIN_COST)
    BCrypt::Password.expects(:create).once.returns(digest)

    post "/api/v1/auth/login", params: {
      email: "nonexistent@example.com",
      password: user_password_test,
      device: @device_info
    }

    assert_response :unauthorized
  end

  test "should login even when OAuth application is missing" do
    user = users(:family_admin)
    password = user_password_test

    # Simulate a fresh instance where seeds were never run
    Doorkeeper::Application.where(name: "Sure Mobile").destroy_all
    MobileDevice.instance_variable_set(:@shared_oauth_application, nil)

    assert_difference("Doorkeeper::Application.count", 1) do
      post "/api/v1/auth/login", params: {
        email: user.email,
        password: password,
        device: @device_info
      }
    end

    assert_response :success
    response_data = JSON.parse(response.body)
    assert response_data["access_token"].present?
    assert response_data["refresh_token"].present?
  end

  test "should not login without device info" do
    user = users(:family_admin)

    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/login", params: {
        email: user.email,
        password: user_password_test
      }
    end

    assert_response :bad_request
    response_data = JSON.parse(response.body)
    assert_equal "Device information is required", response_data["error"]
  end

  test "should refresh access token with valid refresh token" do
    user = users(:family_admin)
    device = user.mobile_devices.create!(@device_info)

    # Create initial token
    initial_token = Doorkeeper::AccessToken.create!(
      application: @shared_app,
      resource_owner_id: user.id,
      mobile_device_id: device.id,
      expires_in: 30.days.to_i,
      scopes: "read_write",
      use_refresh_token: true
    )

    # Wait to ensure different timestamps
    sleep 0.1

    assert_difference("Doorkeeper::AccessToken.count", 1) do
      post "/api/v1/auth/refresh", params: {
        refresh_token: initial_token.refresh_token,
        device: @device_info
      }
    end

    assert_response :success
    response_data = JSON.parse(response.body)

    # New token assertions
    assert response_data["access_token"].present?
    assert response_data["refresh_token"].present?
    assert_not_equal initial_token.token, response_data["access_token"]
    assert_equal 2592000, response_data["expires_in"]

    # Old token should be revoked
    initial_token.reload
    assert initial_token.revoked?
  end

  test "should not refresh for a deactivated user" do
    user = users(:family_admin)
    device = user.mobile_devices.create!(@device_info)

    initial_token = Doorkeeper::AccessToken.create!(
      application: @shared_app,
      resource_owner_id: user.id,
      mobile_device_id: device.id,
      expires_in: 30.days.to_i,
      scopes: "read_write",
      use_refresh_token: true
    )

    user.update_column(:active, false)

    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/refresh", params: {
        refresh_token: initial_token.refresh_token,
        device: @device_info
      }
    end

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "Invalid refresh token", response_data["error"]
    assert_not initial_token.reload.revoked?, "the still-valid old token should be left alone, not silently revoked"
  end

  test "should not refresh a token issued before a password change" do
    user = users(:family_admin)
    device = user.mobile_devices.create!(@device_info)

    initial_token = Doorkeeper::AccessToken.create!(
      application: @shared_app,
      resource_owner_id: user.id,
      mobile_device_id: device.id,
      expires_in: 30.days.to_i,
      scopes: "read_write",
      use_refresh_token: true
    )

    user.update!(password: "NewSecure1!pass", password_confirmation: "NewSecure1!pass")

    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/refresh", params: {
        refresh_token: initial_token.refresh_token,
        device: @device_info
      }
    end

    assert_response :unauthorized
    assert_equal "Invalid refresh token", JSON.parse(response.body)["error"]
    assert initial_token.reload.revoked?
  end

  test "should not refresh with invalid refresh token" do
    assert_no_difference("Doorkeeper::AccessToken.count") do
      post "/api/v1/auth/refresh", params: {
        refresh_token: "invalid_token",
        device: @device_info
      }
    end

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "Invalid refresh token", response_data["error"]
  end

  test "should not refresh without refresh token" do
    post "/api/v1/auth/refresh", params: {
      device: @device_info
    }

    assert_response :bad_request
    response_data = JSON.parse(response.body)
    assert_equal "Refresh token is required", response_data["error"]
  end

  test "should enable ai for authenticated user" do
    user = users(:family_admin)
    user.update!(ai_enabled: false)
    device = user.mobile_devices.create!(@device_info)
    token = Doorkeeper::AccessToken.create!(application: @shared_app, resource_owner_id: user.id, mobile_device_id: device.id, scopes: "read_write")

    patch "/api/v1/auth/enable_ai", headers: {
      "Authorization" => "Bearer #{token.token}",
      "Content-Type" => "application/json"
    }

    assert_response :success
    response_data = JSON.parse(response.body)
    assert_equal true, response_data.dig("user", "ai_enabled")
    assert_equal user.ui_layout, response_data.dig("user", "ui_layout")
    assert_equal true, user.reload.ai_enabled
  end

  test "should require read_write scope to enable ai" do
    user = users(:family_admin)
    user.update!(ai_enabled: false)
    device = user.mobile_devices.create!(@device_info)
    token = Doorkeeper::AccessToken.create!(application: @shared_app, resource_owner_id: user.id, mobile_device_id: device.id, scopes: "read")

    patch "/api/v1/auth/enable_ai", headers: {
      "Authorization" => "Bearer #{token.token}",
      "Content-Type" => "application/json"
    }

    assert_response :forbidden
    response_data = JSON.parse(response.body)
    assert_equal "insufficient_scope", response_data["error"]
    assert_equal "This action requires the 'write' scope", response_data["message"]
    assert_not user.reload.ai_enabled
  end

  test "should require authentication when enabling ai" do
    patch "/api/v1/auth/enable_ai", headers: { "Content-Type" => "application/json" }

    assert_response :unauthorized
  end

  # SSO Link tests
  test "should link existing account via SSO and return tokens" do
    user = users(:family_admin)

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-123",
      email: "google@example.com",
      first_name: "Google",
      last_name: "User",
      name: "Google User",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_difference("OidcIdentity.count", 1) do
      post "/api/v1/auth/sso_link", params: {
        linking_code: linking_code,
        email: user.email,
        password: user_password_test
      }
    end

    assert_response :success
    response_data = JSON.parse(response.body)
    assert response_data["access_token"].present?
    assert response_data["refresh_token"].present?
    assert_equal user.id.to_s, response_data["user"]["id"]

    # Linking code should be consumed
    assert_nil Rails.cache.read("mobile_sso_link:#{linking_code}")
  end

  test "should link SSO for a user whose email row is still legacy plaintext" do
    user = users(:family_admin)
    email = store_legacy_plaintext_email(user)

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-legacy",
      email: "google@example.com",
      first_name: "Google",
      last_name: "User",
      name: "Google User",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_difference("OidcIdentity.count", 1) do
      post "/api/v1/auth/sso_link", params: {
        linking_code: linking_code,
        email: email,
        password: user_password_test
      }
    end

    assert_response :success
    assert_equal user.id.to_s, JSON.parse(response.body)["user"]["id"]
  end

  test "should reject SSO link for a deactivated user even with correct password" do
    user = users(:family_admin)
    user.update_column(:active, false)

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-deactivated",
      email: "google-deactivated@example.com",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_no_difference("OidcIdentity.count") do
      post "/api/v1/auth/sso_link", params: {
        linking_code: linking_code,
        email: user.email,
        password: user_password_test
      }
    end

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "This account has been deactivated. Please contact an administrator.", response_data["error"]

    # Linking code should NOT be consumed on rejection
    assert Rails.cache.read("mobile_sso_link:#{linking_code}").present?, "Expected linking code to survive a rejected link attempt"
  end

  test "should reject SSO link for a user deactivated between the initial check and token issuance" do
    user = users(:family_admin)

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-race",
      email: "google-race@example.com",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    # Simulate deactivation landing after the initial active? check but
    # before issue_token! actually mints a token — SsoAuditLog.log_link!
    # runs in that window in the real flow, so hook the deactivation there.
    SsoAuditLog.stubs(:log_link!).with do |**kwargs|
      kwargs[:user].update_column(:active, false)
      true
    end

    # The identity, the device, and the token mint all run in the same
    # transaction as the locked active? recheck, so a deactivation landing
    # in that window must roll all of it back — nothing may survive a
    # rejected request.
    assert_no_difference [ "OidcIdentity.count", "MobileDevice.count", "Doorkeeper::AccessToken.count" ] do
      post "/api/v1/auth/sso_link", params: {
        linking_code: linking_code,
        email: user.email,
        password: user_password_test
      }
    end

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "This account has been deactivated. Please contact an administrator.", response_data["error"]

    # The code was already consumed before the rejected transaction; it
    # must be restored so the user can retry instead of restarting the
    # whole SSO flow from the IdP.
    assert Rails.cache.read("mobile_sso_link:#{linking_code}").present?, "Expected linking code to be restored after a rejected request"
  end

  test "should restore the linking code when device registration fails during sso_link" do
    user = users(:family_admin)

    linking_code = SecureRandom.urlsafe_base64(32)
    invalid_device_info = @device_info.merge(device_type: "invalid-type")
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-device-failure",
      email: "google-device-failure@example.com",
      device_info: invalid_device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_no_difference [ "OidcIdentity.count", "MobileDevice.count" ] do
      post "/api/v1/auth/sso_link", params: {
        linking_code: linking_code,
        email: user.email,
        password: user_password_test
      }
    end

    assert_response :unprocessable_entity
    response_data = JSON.parse(response.body)
    assert_equal "Failed to register device", response_data["error"]

    assert Rails.cache.read("mobile_sso_link:#{linking_code}").present?, "Expected linking code to be restored after a rejected request"
  end

  test "login rejects a user purged between authentication and the reload fast-path" do
    user = users(:family_admin)
    User.stubs(:authenticate_by_email).returns(user)
    user.stubs(:reload).raises(ActiveRecord::RecordNotFound)

    post "/api/v1/auth/login", params: {
      email: user.email,
      password: user_password_test,
      device: @device_info
    }

    # Must fall through to the same "deactivated" response every other
    # rejection on this endpoint uses, not BaseController's generic
    # record_not_found handler.
    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "This account has been deactivated. Please contact an administrator.", response_data["error"]
  end

  test "should reject SSO link with invalid password" do
    user = users(:family_admin)

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-123",
      email: "google@example.com",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_no_difference("OidcIdentity.count") do
      post "/api/v1/auth/sso_link", params: {
        linking_code: linking_code,
        email: user.email,
        password: "wrong_password"
      }
    end

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "Invalid email or password", response_data["error"]

    # Linking code should NOT be consumed on failed password
    assert Rails.cache.read("mobile_sso_link:#{linking_code}").present?, "Expected linking code to survive a failed attempt"
  end

  test "should reject SSO link when user has MFA enabled" do
    user = users(:family_admin)
    user.update!(otp_required: true, otp_secret: ROTP::Base32.random(32))

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-mfa",
      email: "mfa@example.com",
      first_name: "MFA",
      last_name: "User",
      name: "MFA User",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_no_difference("OidcIdentity.count") do
      post "/api/v1/auth/sso_link", params: {
        linking_code: linking_code,
        email: user.email,
        password: user_password_test
      }
    end

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal true, response_data["mfa_required"]
    assert_match(/MFA/, response_data["error"])

    # Linking code should NOT be consumed on MFA rejection
    assert Rails.cache.read("mobile_sso_link:#{linking_code}").present?, "Expected linking code to survive MFA rejection"
  end

  test "should reject SSO link with expired linking code" do
    post "/api/v1/auth/sso_link", params: {
      linking_code: "expired-code",
      email: "test@example.com",
      password: "password"
    }

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "Linking code is invalid or expired", response_data["error"]
  end

  test "should reject SSO link without linking code" do
    post "/api/v1/auth/sso_link", params: {
      email: "test@example.com",
      password: "password"
    }

    assert_response :bad_request
    response_data = JSON.parse(response.body)
    assert_equal "Linking code is required", response_data["error"]
  end

  test "linking_code is single-use under race" do
    user = users(:family_admin)

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-race-test",
      email: "race@example.com",
      first_name: "Race",
      last_name: "Test",
      name: "Race Test",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    # First request succeeds
    assert_difference("OidcIdentity.count", 1) do
      post "/api/v1/auth/sso_link", params: {
        linking_code: linking_code,
        email: user.email,
        password: user_password_test
      }
    end
    assert_response :success

    # Second request with the same code is rejected
    assert_no_difference("OidcIdentity.count") do
      post "/api/v1/auth/sso_link", params: {
        linking_code: linking_code,
        email: user.email,
        password: user_password_test
      }
    end
    assert_response :unauthorized
    assert_equal "Linking code is invalid or expired", JSON.parse(response.body)["error"]
    assert_nil Rails.cache.read("mobile_sso_link:#{linking_code}")
  end

  # SSO Create Account tests
  test "should create new account via SSO and return tokens" do
    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-456",
      email: "newgoogleuser@example.com",
      first_name: "New",
      last_name: "GoogleUser",
      name: "New GoogleUser",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_difference([ "User.count", "OidcIdentity.count" ], 1) do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "New",
        last_name: "GoogleUser"
      }
    end

    assert_response :success
    response_data = JSON.parse(response.body)
    assert response_data["access_token"].present?
    assert response_data["refresh_token"].present?
    assert_equal "newgoogleuser@example.com", response_data["user"]["email"]
    assert_equal "New", response_data["user"]["first_name"]
    assert_equal "GoogleUser", response_data["user"]["last_name"]

    # Linking code should be consumed
    assert_nil Rails.cache.read("mobile_sso_link:#{linking_code}")
  end

  test "sso_create_account makes new family creator admin even when provider default role is member" do
    AuthConfig.stubs(:sso_providers).returns([
      { name: "google_oauth2", strategy: "google_oauth2", settings: { default_role: "member" } }
    ])
    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-member-default",
      email: "member-default@example.com",
      first_name: "Member",
      last_name: "Default",
      name: "Member Default",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_difference([ "User.count", "OidcIdentity.count", "Family.count" ], 1) do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "Member",
        last_name: "Default"
      }
    end

    assert_response :success
    new_user = User.find_by!(email: "member-default@example.com")
    assert_equal "admin", new_user.role
    assert new_user.admin?
  end

  test "sso_create_account preserves super admin provider default for new family creator" do
    AuthConfig.stubs(:sso_providers).returns([
      { name: "google_oauth2", strategy: "google_oauth2", settings: { default_role: "super_admin" } }
    ])
    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-super-admin-default",
      email: "super-admin-default@example.com",
      first_name: "Super",
      last_name: "Default",
      name: "Super Default",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_difference([ "User.count", "OidcIdentity.count", "Family.count" ], 1) do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "Super",
        last_name: "Default"
      }
    end

    assert_response :success
    new_user = User.find_by!(email: "super-admin-default@example.com")
    assert_equal "super_admin", new_user.role
    assert new_user.admin?
  end

  test "sso_create_account without an invitation is rejected under invite_only without consuming linking code" do
    Setting.onboarding_state = "invite_only"
    Setting.invite_only_default_family_id = SecureRandom.uuid

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-stale-default",
      email: "stalesso@example.com",
      first_name: "Stale",
      last_name: "Sso",
      name: "Stale Sso",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_no_difference([ "User.count", "OidcIdentity.count", "Family.count" ]) do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "Stale",
        last_name: "Sso"
      }
    end

    assert_response :forbidden
    assert_equal INVITE_ONLY_MESSAGE, JSON.parse(response.body)["error"]
    assert Rails.cache.read("mobile_sso_link:#{linking_code}").present?
  end

  test "sso_create_account does not join the invite-only default family without an invitation" do
    default_family = families(:empty)
    Setting.onboarding_state = "invite_only"
    Setting.invite_only_default_family_id = default_family.id.to_s

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-default-family",
      email: "defaultsso@example.com",
      first_name: "Default",
      last_name: "Sso",
      name: "Default Sso",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_no_difference([ "User.count", "OidcIdentity.count", "Family.count" ]) do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "Default",
        last_name: "Sso"
      }
    end

    assert_response :forbidden
    assert_equal INVITE_ONLY_MESSAGE, JSON.parse(response.body)["error"]
  end

  test "sso_create_account accepts pending invitation before invite-only default family" do
    default_family = families(:empty)
    invitation = invitations(:two)
    Setting.onboarding_state = "invite_only"
    Setting.invite_only_default_family_id = default_family.id.to_s

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-invited-family",
      email: invitation.email,
      first_name: "Invited",
      last_name: "Sso",
      name: "Invited Sso",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_difference([ "User.count", "OidcIdentity.count" ], 1) do
      assert_no_difference("Family.count") do
        post "/api/v1/auth/sso_create_account", params: {
          linking_code: linking_code,
          first_name: "Invited",
          last_name: "Sso"
        }
      end
    end

    assert_response :success
    user = User.find_by!(email: invitation.email)
    assert_equal invitation.family, user.family
    assert_equal invitation.role, user.role
    assert_not_nil invitation.reload.accepted_at
  end

  test "should reject SSO create account when not allowed" do
    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-789",
      email: "blocked@example.com",
      first_name: "Blocked",
      last_name: "User",
      device_info: @device_info.stringify_keys,
      allow_account_creation: false
    }, expires_in: 10.minutes)

    assert_no_difference("User.count") do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "Blocked",
        last_name: "User"
      }
    end

    assert_response :forbidden
    response_data = JSON.parse(response.body)
    assert_match(/disabled/, response_data["error"])

    # Linking code should NOT be consumed on rejection
    assert Rails.cache.read("mobile_sso_link:#{linking_code}").present?, "Expected linking code to survive a rejected create account attempt"
  end

  test "should reject SSO create account with expired linking code" do
    post "/api/v1/auth/sso_create_account", params: {
      linking_code: "expired-code",
      first_name: "Test",
      last_name: "User"
    }

    assert_response :unauthorized
    response_data = JSON.parse(response.body)
    assert_equal "Linking code is invalid or expired", response_data["error"]
  end

  test "should reject SSO create account without linking code" do
    post "/api/v1/auth/sso_create_account", params: {
      first_name: "Test",
      last_name: "User"
    }

    assert_response :bad_request
    response_data = JSON.parse(response.body)
    assert_equal "Linking code is required", response_data["error"]
  end

  test "should return 422 when SSO create account fails user validation" do
    existing_user = users(:family_admin)

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-dup-email",
      email: existing_user.email,
      first_name: "Duplicate",
      last_name: "Email",
      name: "Duplicate Email",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_no_difference([ "User.count", "OidcIdentity.count" ]) do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "Duplicate",
        last_name: "Email"
      }
    end

    assert_response :unprocessable_entity
    response_data = JSON.parse(response.body)
    assert response_data["errors"].any? { |e| e.match?(/email/i) }, "Expected email validation error in: #{response_data["errors"]}"
  end

  test "sso_create_account rolls back user when OIDC identity creation fails" do
    email = "mobile-rollback@example.com"
    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-rollback",
      email: email,
      first_name: "Mobile",
      last_name: "Rollback",
      name: "Mobile Rollback",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)
    OidcIdentity.stubs(:create_from_omniauth).raises(
      ActiveRecord::RecordNotUnique,
      'PG::UniqueViolation: ERROR:  duplicate key value violates unique constraint "index_oidc_identities_on_provider_and_uid" ' \
      "DETAIL:  Key (provider, uid)=(google_oauth2, google-uid-rollback) already exists."
    )

    assert_no_difference([ "User.count", "OidcIdentity.count", "Family.count" ]) do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "Mobile",
        last_name: "Rollback"
      }
    end

    assert_response :unprocessable_entity
    assert_nil User.find_by(email: email)

    # The database's own message names the index and echoes the values.
    errors = JSON.parse(response.body)["errors"]
    assert_equal [ "An account or sign-in identity with these details already exists" ], errors
    assert_not_includes response.body, "index_oidc_identities"
    assert_not_includes response.body, "google-uid-rollback"
  end

  test "sso_create_account linking_code single-use under race" do
    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "google_oauth2",
      uid: "google-uid-race-create",
      email: "raceuser@example.com",
      first_name: "Race",
      last_name: "CreateUser",
      name: "Race CreateUser",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    # First request succeeds
    assert_difference([ "User.count", "OidcIdentity.count" ], 1) do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "Race",
        last_name: "CreateUser"
      }
    end
    assert_response :success

    # Second request with the same code is rejected
    assert_no_difference([ "User.count", "OidcIdentity.count" ]) do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "Race",
        last_name: "CreateUser"
      }
    end
    assert_response :unauthorized
    assert_equal "Linking code is invalid or expired", JSON.parse(response.body)["error"]
    assert_nil Rails.cache.read("mobile_sso_link:#{linking_code}")
  end

  test "should return forbidden when ai is not available" do
    user = users(:family_admin)
    user.update!(ai_enabled: false)
    device = user.mobile_devices.create!(@device_info)
    token = Doorkeeper::AccessToken.create!(application: @shared_app, resource_owner_id: user.id, mobile_device_id: device.id, scopes: "read_write")
    User.any_instance.stubs(:ai_available?).returns(false)

    patch "/api/v1/auth/enable_ai", headers: {
      "Authorization" => "Bearer #{token.token}",
      "Content-Type" => "application/json"
    }

    assert_response :forbidden
    response_data = JSON.parse(response.body)
    assert_equal "AI is not available for your account", response_data["error"]
    assert_not user.reload.ai_enabled
  end

  test "mobile SSO onboarding via invitation shares existing family accounts when family shares by default" do
    family = families(:dylan_family)
    family.update!(default_account_sharing: "shared")
    invitation = family.invitations.create!(
      email: "mobile-invitee@example.com", role: "member", inviter: users(:family_admin)
    )

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "openid_connect",
      uid: "mobile-invite-uid-1",
      issuer: "https://test.example.com",
      email: invitation.email,
      first_name: "Mobile",
      last_name: "Invitee",
      name: "Mobile Invitee",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_difference("User.count", 1) do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "Mobile",
        last_name: "Invitee"
      }
    end

    assert_response :success
    invitee = User.find_by(email: invitation.email)
    assert_not_nil invitee
    assert_equal family.id, invitee.family_id
    assert_equal "https://test.example.com", invitee.oidc_identities.sole.issuer
    assert_equal family.accounts.pluck(:id).sort,
      AccountShare.where(user: invitee).pluck(:account_id).sort
  end

  test "mobile SSO cannot use a cached linking code after its identity is removed" do
    identity = oidc_identities(:bob_google)
    SsoIdentityBlock.block_all!(OidcIdentity.where(id: identity.id), identity_label: identity.user.email)
    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: identity.provider,
      uid: identity.uid,
      email: "removed-mobile-sso@example.com",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    assert_no_difference("User.count") do
      post "/api/v1/auth/sso_create_account", params: {
        linking_code: linking_code,
        first_name: "Removed",
        last_name: "User"
      }
    end

    assert_response :forbidden
    assert_nil Rails.cache.read("mobile_sso_link:#{linking_code}")
  end

  test "mobile SSO cannot link an account after its provider is disabled" do
    user = users(:family_admin)
    user.sessions.destroy_all
    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "openid_connect",
      uid: "disabled-provider-link-uid",
      email: user.email,
      issuer: "https://test.example.com",
      device_info: @device_info.stringify_keys
    }, expires_in: 10.minutes)
    AuthConfig.stubs(:sso_providers).returns([])

    assert_no_difference [
      "OidcIdentity.count",
      "MobileDevice.count",
      "Doorkeeper::AccessToken.count",
      'SsoAuditLog.by_event("login").count'
    ] do
      post "/api/v1/auth/sso_link", params: {
        linking_code: linking_code,
        email: user.email,
        password: user_password_test
      }
    end

    assert_response :forbidden
    assert_nil Rails.cache.read("mobile_sso_link:#{linking_code}")
  end

  test "mobile SSO cannot create an account after its provider is disabled" do
    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "openid_connect",
      uid: "disabled-provider-create-uid",
      email: "disabled-provider@example.com",
      issuer: "https://test.example.com",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)
    AuthConfig.stubs(:sso_providers).returns([])

    assert_no_difference [ "User.count", "Family.count", "OidcIdentity.count", "MobileDevice.count", "Doorkeeper::AccessToken.count" ] do
      post "/api/v1/auth/sso_create_account", params: { linking_code: linking_code }
    end

    assert_response :forbidden
    assert_nil Rails.cache.read("mobile_sso_link:#{linking_code}")
  end

  test "mobile SSO onboarding via invitation shares nothing when family sharing is private" do
    family = families(:dylan_family)
    family.update!(default_account_sharing: "private")
    invitation = family.invitations.create!(
      email: "mobile-private@example.com", role: "member", inviter: users(:family_admin)
    )

    linking_code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso_link:#{linking_code}", {
      provider: "openid_connect",
      uid: "mobile-private-uid-1",
      issuer: "https://test.example.com",
      email: invitation.email,
      first_name: "Mobile",
      last_name: "Private",
      name: "Mobile Private",
      device_info: @device_info.stringify_keys,
      allow_account_creation: true
    }, expires_in: 10.minutes)

    post "/api/v1/auth/sso_create_account", params: {
      linking_code: linking_code,
      first_name: "Mobile",
      last_name: "Private"
    }

    assert_response :success
    invitee = User.find_by(email: invitation.email)
    assert_not_nil invitee
    assert_equal family.id, invitee.family_id
    assert_equal 0, AccountShare.where(user: invitee).count
  end

  test "sso_providers lists configured providers without secrets" do
    AuthConfig.unstub(:sso_providers)
    FeatureFlags.stubs(:db_sso_providers?).returns(false)
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { id: "authentik", name: "authentik", strategy: "openid_connect", label: "Authentik", client_secret: "shh", issuer: "https://idp.example.com" },
      { id: "oidc", name: "openid_connect", strategy: "openid_connect", label: "", client_secret: "shh" },
      { id: "google", name: "google_oauth2", strategy: "google_oauth2", client_secret: "shh" },
      { name: "my_keycloak", strategy: "openid_connect" }
    ])

    get "/api/v1/auth/sso_providers"

    assert_response :success
    assert_equal [
      { "name" => "authentik", "strategy" => "openid_connect", "label" => "Authentik" },
      { "name" => "openid_connect", "strategy" => "openid_connect", "label" => "Sign in with OpenID Connect" },
      { "name" => "google_oauth2", "strategy" => "google_oauth2", "label" => "Sign in with Google" },
      { "name" => "my_keycloak", "strategy" => "openid_connect", "label" => "My Keycloak" }
    ], JSON.parse(response.body)["providers"]
    assert_not_includes response.body, "shh"
  end

  test "sso_providers reflects database provider additions and disablement without restarting" do
    AuthConfig.unstub(:sso_providers)
    FeatureFlags.stubs(:db_sso_providers?).returns(true)
    Rails.configuration.x.auth.stubs(:sso_providers).returns([])
    provider = {
      "name" => "live_oidc", "strategy" => "openid_connect", "label" => "Live SSO",
      "issuer" => "https://idp.example.com", "client_id" => "client-id", "client_secret" => "private-secret"
    }
    ProviderLoader.stubs(:load_providers).returns([ provider ])

    get "/api/v1/auth/sso_providers"

    assert_response :success
    assert_equal [ { "name" => "live_oidc", "strategy" => "openid_connect", "label" => "Live SSO" } ], JSON.parse(response.body)["providers"]
    assert_not_includes response.body, "private-secret"
    assert_not_includes response.body, "https://idp.example.com"
    get "/auth/mobile/live_oidc", params: { device_id: "live-device", device_name: "Test", device_type: "ios" }
    assert_response :success

    ProviderLoader.stubs(:load_providers).returns([])
    get "/api/v1/auth/sso_providers"

    assert_response :success
    assert_empty JSON.parse(response.body)["providers"]
    get "/auth/mobile/live_oidc", params: { device_id: "live-device", device_name: "Test", device_type: "ios" }
    assert_response :redirect
    assert_equal "invalid_provider", Rack::Utils.parse_query(URI.parse(response.location).query)["error"]
  end

  test "sso_providers returns an empty list when no providers are configured" do
    AuthConfig.unstub(:sso_providers)
    FeatureFlags.stubs(:db_sso_providers?).returns(false)
    Rails.configuration.x.auth.stubs(:sso_providers).returns([])

    get "/api/v1/auth/sso_providers"

    assert_response :success
    assert_equal [], JSON.parse(response.body)["providers"]
  end

  # Apple Sign-In tests
  test "apple_sign_in logs in returning user by existing Apple UID" do
    user = users(:family_admin)
    apple_uid = "apple.uid.returning"
    OidcIdentity.create!(
      user: user,
      provider: "apple",
      uid: apple_uid,
      issuer: AppleSignIn::ISSUER,
      info: { email: user.email },
      last_authenticated_at: 1.day.ago
    )

    AppleSignIn.stubs(:verify!).returns({ "sub" => apple_uid, "email" => user.email })

    assert_no_difference("User.count") do
      assert_difference("Doorkeeper::AccessToken.count", 1) do
        post "/api/v1/auth/apple_sign_in", params: {
          identity_token: "fake.token",
          device: @device_info
        }
      end
    end

    assert_response :success
    data = JSON.parse(response.body)
    assert data["access_token"].present?
    assert_equal user.id.to_s, data["user"]["id"]
  end

  test "apple_sign_in refuses a removed native identity even when its email matches an existing account" do
    user = users(:family_admin)
    uid = "apple.removed"
    identity = user.oidc_identities.create!(provider: "apple", uid: uid, issuer: AppleSignIn::ISSUER)
    SsoIdentityBlock.block_all!(OidcIdentity.where(id: identity.id), identity_label: user.email)
    identity.destroy!
    AppleSignIn.stubs(:verify!).returns({ "sub" => uid, "email" => user.email })

    assert_no_difference [ "User.count", "OidcIdentity.count", "Doorkeeper::AccessToken.count" ] do
      post "/api/v1/auth/apple_sign_in", params: { identity_token: "fake.token", device: @device_info }
    end

    assert_response :forbidden
  end

  test "apple_sign_in links existing user by email when no Apple UID identity exists" do
    user = users(:family_admin)
    apple_uid = "apple.uid.new-for-existing-email"

    AppleSignIn.stubs(:verify!).returns({ "sub" => apple_uid, "email" => user.email })

    assert_no_difference("User.count") do
      assert_difference("OidcIdentity.count", 1) do
        assert_difference("Doorkeeper::AccessToken.count", 1) do
          post "/api/v1/auth/apple_sign_in", params: {
            identity_token: "fake.token",
            device: @device_info
          }
        end
      end
    end

    assert_response :success
    data = JSON.parse(response.body)
    assert_equal user.id.to_s, data["user"]["id"]
    assert OidcIdentity.exists?(user: user, provider: "apple", uid: apple_uid)
  end

  test "apple_sign_in auto-link revokes logins on other devices" do
    user = users(:family_admin)
    other_device = MobileDevice.upsert_device!(user, device_id: "registrant-phone", device_name: "Other", device_type: "android", os_version: "14", app_version: "1.0")
    other_device.issue_token!
    AppleSignIn.stubs(:verify!).returns({ "sub" => "apple.uid.revoke-on-link", "email" => user.email })

    post "/api/v1/auth/apple_sign_in", params: { identity_token: "fake.token", device: @device_info }

    assert_response :success
    assert_empty other_device.active_tokens
    new_token = JSON.parse(response.body)["access_token"]
    assert_not Doorkeeper::AccessToken.by_token(new_token).revoked?
  end

  test "apple_sign_in creates new account for unknown Apple ID with email in JWT" do
    apple_uid = "apple.uid.brand-new"
    apple_email = "brandnew@example.com"

    AppleSignIn.stubs(:verify!).returns({ "sub" => apple_uid, "email" => apple_email })

    assert_difference("User.count", 1) do
      assert_difference("OidcIdentity.count", 1) do
        assert_difference("Doorkeeper::AccessToken.count", 1) do
          post "/api/v1/auth/apple_sign_in", params: {
            identity_token: "fake.token",
            first_name: "Apple",
            last_name: "Reviewer",
            device: @device_info
          }
        end
      end
    end

    assert_response :success
    data = JSON.parse(response.body)
    assert data["access_token"].present?
    assert_equal apple_email, data["user"]["email"]
    assert_equal "Apple", data["user"]["first_name"]

    new_user = User.find_by!(email: apple_email)
    assert OidcIdentity.exists?(user: new_user, provider: "apple", uid: apple_uid)
    assert_nil new_user.password_digest, "Apple-created account must be SSO-only (no password digest)"
    assert new_user.sso_only?, "Apple-created account must be SSO-only"
  end

  test "apple_sign_in new account with pending invitation joins invitation family and role" do
    invitation = invitations(:one)
    apple_uid = "apple.uid.invited"

    AppleSignIn.stubs(:verify!).returns({ "sub" => apple_uid, "email" => invitation.email })

    assert_difference("User.count", 1) do
      post "/api/v1/auth/apple_sign_in", params: {
        identity_token: "fake.token",
        device: @device_info
      }
    end

    assert_response :success
    new_user = User.find_by!(email: invitation.email)
    assert_equal invitation.family, new_user.family
    assert_equal invitation.role, new_user.role
    assert_nil new_user.password_digest
    assert invitation.reload.accepted_at.present?, "invitation should be marked accepted"
  end

  test "apple_sign_in applies invitation country_code to new user" do
    invitation = invitations(:one)
    invitation.update_column(:country_code, "RW")

    AppleSignIn.stubs(:verify!).returns({ "sub" => "apple.uid.rw", "email" => invitation.email })

    post "/api/v1/auth/apple_sign_in", params: {
      identity_token: "fake.token",
      device: @device_info
    }

    assert_response :success
    new_user = User.find_by!(email: invitation.email)
    assert_equal "RW", new_user.country_code
    assert_not new_user.requires_country_confirmation?
  end

  test "apple_sign_in new account without an invitation is rejected under invite_only" do
    Setting.onboarding_state = "invite_only"
    Setting.invite_only_default_family_id = 0.to_s  # non-existent family

    apple_uid = "apple.uid.blocked"
    apple_email = "blocked@example.com"

    AppleSignIn.stubs(:verify!).returns({ "sub" => apple_uid, "email" => apple_email })

    assert_no_difference("User.count") do
      post "/api/v1/auth/apple_sign_in", params: {
        identity_token: "fake.token",
        device: @device_info
      }
    end

    assert_response :forbidden
    assert_equal INVITE_ONLY_MESSAGE, JSON.parse(response.body)["error"]
  end

  test "apple_sign_in new account does not join the invite-only default family without an invitation" do
    default_family = families(:empty)
    Setting.onboarding_state = "invite_only"
    Setting.invite_only_default_family_id = default_family.id.to_s

    apple_uid = "apple.uid.default-family"
    apple_email = "applefamily@example.com"

    AppleSignIn.stubs(:verify!).returns({ "sub" => apple_uid, "email" => apple_email })

    assert_no_difference([ "User.count", "Family.count" ]) do
      post "/api/v1/auth/apple_sign_in", params: {
        identity_token: "fake.token",
        device: @device_info
      }
    end

    assert_response :forbidden
    assert_equal INVITE_ONLY_MESSAGE, JSON.parse(response.body)["error"]
  end

  test "apple_sign_in ignores a client-supplied email when Apple's token has none" do
    user = users(:family_admin)
    MobileDevice.instance_variable_set(:@shared_oauth_application, nil)
    existing_device = MobileDevice.upsert_device!(user, device_id: "victim-phone", device_name: "Phone", device_type: "ios", os_version: "17", app_version: "1.0")
    existing_device.issue_token!
    AppleSignIn.stubs(:verify!).returns({ "sub" => "apple.uid.no-email-claim" })

    assert_no_difference([ "User.count", "OidcIdentity.count" ]) do
      post "/api/v1/auth/apple_sign_in", params: { identity_token: "fake.token", email: user.email, device: @device_info }
    end

    assert_response :unprocessable_entity
    assert_match(/email/, JSON.parse(response.body)["error"])
    assert existing_device.active_tokens.any?, "the account's existing logins must be left alone"
  end

  test "apple_sign_in returns 422 when no email in JWT and no email param" do
    apple_uid = "apple.uid.no-email"

    AppleSignIn.stubs(:verify!).returns({ "sub" => apple_uid, "email" => nil })

    assert_no_difference("User.count") do
      post "/api/v1/auth/apple_sign_in", params: {
        identity_token: "fake.token",
        device: @device_info
      }
    end

    assert_response :unprocessable_entity
    data = JSON.parse(response.body)
    assert_match(/email/, data["error"])
  end

  test "apple_sign_in returns 401 for invalid identity token" do
    AppleSignIn.stubs(:verify!).raises(AppleSignIn::Error, "Signature verification failed")

    assert_no_difference("User.count") do
      post "/api/v1/auth/apple_sign_in", params: {
        identity_token: "bad.token",
        device: @device_info
      }
    end

    assert_response :unauthorized
    data = JSON.parse(response.body)
    assert_equal "Invalid Apple identity token", data["error"]
  end

  test "apple_sign_in returns 400 without device info" do
    AppleSignIn.stubs(:verify!).returns({ "sub" => "uid", "email" => "test@example.com" })

    assert_no_difference("User.count") do
      post "/api/v1/auth/apple_sign_in", params: {
        identity_token: "fake.token"
      }
    end

    assert_response :bad_request
    data = JSON.parse(response.body)
    assert_equal "Device information is required", data["error"]
  end

  test "apple_sign_in returns 400 without identity token" do
    post "/api/v1/auth/apple_sign_in", params: {
      device: @device_info
    }

    assert_response :bad_request
    data = JSON.parse(response.body)
    assert_equal "identity_token is required", data["error"]
  end

  # ── Password reset ────────────────────────────────────────────────────────

  test "request_password_reset returns 200 and queues email for known user" do
    user = User.create!(
      email: "resetme@example.com",
      password: "SecurePass123!",
      first_name: "Reset",
      last_name: "Me",
      family: Family.create!(name: "Reset Family", currency: "USD")
    )

    assert_enqueued_emails 1 do
      post "/api/v1/auth/password_reset", params: { email: user.email }
    end

    assert_response :ok
    data = JSON.parse(response.body)
    assert_includes data["message"], "reset link"
  end

  test "request_password_reset returns 200 for unknown email without sending email" do
    assert_enqueued_emails 0 do
      post "/api/v1/auth/password_reset", params: { email: "nobody@example.com" }
    end

    assert_response :ok
  end

  test "request_password_reset does not send email for SSO-only user" do
    user = User.create!(
      email: "ssouser@example.com",
      first_name: "SSO",
      last_name: "User",
      skip_password_validation: true,
      family: Family.create!(name: "SSO Family", currency: "USD")
    )
    OidcIdentity.create!(
      user: user,
      provider: "google_oauth2",
      uid: "google-uid-999",
      issuer: "https://accounts.google.com",
      info: { email: user.email },
      last_authenticated_at: Time.current
    )

    assert_enqueued_emails 0 do
      post "/api/v1/auth/password_reset", params: { email: user.email }
    end

    assert_response :ok
  end

  test "request_password_reset does not send email when password features disabled" do
    Rails.configuration.x.auth.local_login_enabled = false

    user = User.create!(
      email: "disabled@example.com",
      password: "SecurePass123!",
      first_name: "Dis",
      last_name: "Abled",
      family: Family.create!(name: "Disabled Family", currency: "USD")
    )

    assert_enqueued_emails 0 do
      post "/api/v1/auth/password_reset", params: { email: user.email }
    end

    assert_response :ok
  ensure
    Rails.configuration.x.auth.local_login_enabled = nil
  end

  test "reset_password updates password with valid token" do
    user = User.create!(
      email: "validtoken@example.com",
      password: "OldPass123!",
      first_name: "Valid",
      last_name: "Token",
      family: Family.create!(name: "Valid Family", currency: "USD")
    )
    token = user.generate_token_for(:password_reset)

    patch "/api/v1/auth/password_reset", params: {
      token: token,
      password: "NewPass456!",
      password_confirmation: "NewPass456!"
    }

    assert_response :ok
    data = JSON.parse(response.body)
    assert_includes data["message"], "updated"
    assert user.reload.authenticate("NewPass456!")
  end

  test "reset_password signs the account out on every device" do
    user = User.create!(
      email: "revokeonreset@example.com",
      password: "OldPass123!",
      first_name: "Revoke",
      last_name: "Reset",
      family: Family.create!(name: "Revoke Family", currency: "USD")
    )
    phone = MobileDevice.upsert_device!(user, device_id: "reset-phone", device_name: "Phone", device_type: "ios", os_version: "17", app_version: "1.0")
    other = MobileDevice.upsert_device!(user, device_id: "reset-other", device_name: "Other", device_type: "android", os_version: "14", app_version: "1.0")
    old_token = phone.issue_token![:access_token]
    other.issue_token!

    patch "/api/v1/auth/password_reset", params: {
      token: user.generate_token_for(:password_reset),
      password: "NewPass456!",
      password_confirmation: "NewPass456!"
    }

    assert_response :ok
    assert_empty phone.active_tokens
    assert_empty other.active_tokens

    get "/api/v1/accounts", headers: { "Authorization" => "Bearer #{old_token}" }
    assert_response :unauthorized
  end

  test "reset_password returns 422 for invalid token" do
    patch "/api/v1/auth/password_reset", params: {
      token: "totallyinvalidtoken",
      password: "NewPass456!",
      password_confirmation: "NewPass456!"
    }

    assert_response :unprocessable_entity
    data = JSON.parse(response.body)
    assert_includes data["error"], "invalid"
  end

  test "reset_password returns 403 when password features disabled" do
    Rails.configuration.x.auth.local_login_enabled = false

    patch "/api/v1/auth/password_reset", params: {
      token: "anytoken",
      password: "NewPass456!",
      password_confirmation: "NewPass456!"
    }

    assert_response :forbidden
  ensure
    Rails.configuration.x.auth.local_login_enabled = nil
  end

  test "reset_password returns 422 for SSO-only user token" do
    user = User.create!(
      email: "ssoresetblock@example.com",
      first_name: "SSO",
      last_name: "Block",
      skip_password_validation: true,
      family: Family.create!(name: "SSO Block Family", currency: "USD")
    )
    OidcIdentity.create!(
      user: user,
      provider: "google_oauth2",
      uid: "google-uid-sso-block",
      issuer: "https://accounts.google.com",
      info: { email: user.email },
      last_authenticated_at: Time.current
    )
    token = user.generate_token_for(:password_reset)

    patch "/api/v1/auth/password_reset", params: {
      token: token,
      password: "NewPass456!",
      password_confirmation: "NewPass456!"
    }

    assert_response :unprocessable_entity
    data = JSON.parse(response.body)
    assert_includes data["error"], "social sign-in"
  end

  # Email verification (issue #106)
  test "email signup without an invitation sends a verification email and stays unverified" do
    assert_enqueued_emails 1 do
      post "/api/v1/auth/signup", params: {
        user: { email: "verifyme@example.com", password: "SecurePass123!", first_name: "Verify", last_name: "Me" },
        device: @device_info
      }
    end

    assert_response :created
    assert_equal false, JSON.parse(response.body).dig("user", "email_verified")
    assert_not User.find_by!(email: "verifyme@example.com").email_verified?
  end

  test "email signup with the token from an emailed invitation is verified at once" do
    invitation = invitations(:one)
    invitation.update!(email_sent_at: 1.day.ago)

    assert_no_enqueued_emails do
      post "/api/v1/auth/signup", params: {
        user: { email: invitation.email, password: "SecurePass123!", first_name: "In", last_name: "Vited", invitation: invitation.token },
        device: @device_info
      }
    end

    assert_response :created
    assert_equal true, JSON.parse(response.body).dig("user", "email_verified")
  end

  test "email signup with a token from an invitation that was never emailed stays unverified" do
    invitation = invitations(:one)

    assert_enqueued_emails 1 do
      post "/api/v1/auth/signup", params: {
        user: { email: invitation.email, password: "SecurePass123!", first_name: "In", last_name: "Vited", invitation: invitation.token },
        device: @device_info
      }
    end

    assert_response :created
    assert_equal false, JSON.parse(response.body).dig("user", "email_verified")
  end

  test "invite_only email signup takes the seat reserved for that email and starts unverified" do
    invitation = invitations(:one) # a bulk-invite style seat: nothing emailed, no token used
    Setting.onboarding_state = "invite_only"

    assert_enqueued_emails 1 do
      post "/api/v1/auth/signup", params: {
        user: { email: invitation.email, password: "SecurePass123!", first_name: "Seat", last_name: "Holder" },
        device: @device_info
      }
    end

    assert_response :created
    user = User.find_by!(email: invitation.email)
    assert_equal invitation.family, user.family
    assert_not user.email_verified?
    assert_not_nil invitation.reload.accepted_at
  end

  test "email signup without a token does not claim an invitation that was emailed" do
    invitation = invitations(:one)
    invitation.update!(email_sent_at: 1.day.ago)

    post "/api/v1/auth/signup", params: {
      user: { email: invitation.email, password: "SecurePass123!", first_name: "Not", last_name: "Invited" },
      device: @device_info
    }

    assert_response :created
    assert_not_equal invitation.family, User.find_by!(email: invitation.email).family
    assert_nil invitation.reload.accepted_at
  end

  test "invite_only email signup without a token is refused for an emailed invitation" do
    invitation = invitations(:one)
    invitation.update!(email_sent_at: 1.day.ago)
    Setting.onboarding_state = "invite_only"

    assert_no_difference "User.count" do
      post "/api/v1/auth/signup", params: {
        user: { email: invitation.email, password: "SecurePass123!", first_name: "Not", last_name: "Invited" },
        device: @device_info
      }
    end

    assert_response :forbidden
  end

  test "resend_email_verification requires write permission" do
    assert_no_enqueued_emails do
      post "/api/v1/auth/resend_email_verification"
      assert_response :unauthorized

      key = verification_key(users(:unverified), scope: "read")
      post "/api/v1/auth/resend_email_verification", headers: api_headers(key)
      assert_response :forbidden
    end
  end

  test "resend_email_verification sends to unverified users and is rate limited" do
    headers = api_headers(verification_key(users(:unverified)))

    3.times do
      assert_enqueued_emails 1 do
        post "/api/v1/auth/resend_email_verification", headers: headers
      end
      assert_response :success
    end

    assert_no_enqueued_emails do
      post "/api/v1/auth/resend_email_verification", headers: headers
    end
    assert_response :too_many_requests
  end

  test "resend_email_verification tells verified users they are done" do
    assert_no_enqueued_emails do
      post "/api/v1/auth/resend_email_verification", headers: api_headers(verification_key(users(:family_admin)))
    end

    assert_response :success
    assert_equal true, JSON.parse(response.body).dig("user", "email_verified")
  end

  test "sso_link verifies only when the trusted provider proved the account's own email" do
    user = users(:unverified)

    post "/api/v1/auth/sso_link", params: {
      linking_code: cache_linking_code(provider: "google_oauth2", email: "someone-else@example.com"),
      email: user.email,
      password: user_password_test
    }
    assert_response :success
    assert_not user.reload.email_verified?

    post "/api/v1/auth/sso_link", params: {
      linking_code: cache_linking_code(provider: "google_oauth2", email: user.email, uid: "google-uid-match"),
      email: user.email,
      password: user_password_test
    }
    assert_response :success
    assert user.reload.email_verified?
  end

  test "apple_sign_in ignores a client-supplied email" do
    user = users(:family_admin)
    AppleSignIn.stubs(:verify!).returns({ "sub" => "apple.uid.no-email-claim" })

    assert_no_difference([ "User.count", "OidcIdentity.count" ]) do
      post "/api/v1/auth/apple_sign_in", params: { identity_token: "fake.token", email: user.email, device: @device_info }
    end

    assert_response :unprocessable_entity
  end

  test "apple_sign_in auto-link onto an unverified password account wipes the password and verifies" do
    user = users(:unverified)
    AppleSignIn.stubs(:verify!).returns({ "sub" => "apple.uid.claims-unverified", "email" => user.email })

    post "/api/v1/auth/apple_sign_in", params: { identity_token: "fake.token", device: @device_info }

    assert_response :success
    user.reload
    assert user.email_verified?
    assert_nil user.password_digest
    assert_equal true, JSON.parse(response.body).dig("user", "email_verified")
  end

  test "apple_sign_in returning identity with a different email does not verify the account" do
    user = users(:unverified)
    OidcIdentity.create!(user: user, provider: "apple", uid: "apple.uid.other-email", issuer: AppleSignIn::ISSUER, info: { email: "relay@privaterelay.appleid.com" })
    AppleSignIn.stubs(:verify!).returns({ "sub" => "apple.uid.other-email", "email" => "relay@privaterelay.appleid.com" })

    post "/api/v1/auth/apple_sign_in", params: { identity_token: "fake.token", device: @device_info }

    assert_response :success
    user.reload
    assert_not user.email_verified?
    assert_not_nil user.password_digest
  end

  test "apple_sign_in new account is verified" do
    AppleSignIn.stubs(:verify!).returns({ "sub" => "apple.uid.new-verified", "email" => "new-apple@example.com" })

    post "/api/v1/auth/apple_sign_in", params: { identity_token: "fake.token", device: @device_info }

    assert_response :success
    assert User.find_by!(email: "new-apple@example.com").email_verified?
  end

  test "reset_password verifies the email and clears MFA set up before verification" do
    user = users(:unverified)
    user.setup_mfa!
    user.enable_mfa!

    patch "/api/v1/auth/password_reset", params: {
      token: user.generate_token_for(:password_reset),
      password: "NewPass456!",
      password_confirmation: "NewPass456!"
    }

    assert_response :ok
    user.reload
    assert user.email_verified?
    assert_not user.otp_required?
  end

  test "sso_exchange returns the verification state" do
    code = SecureRandom.urlsafe_base64(32)
    Rails.cache.write("mobile_sso:#{code}", {
      access_token: "a", refresh_token: "r", token_type: "Bearer", expires_in: 3600, created_at: Time.current.to_i,
      user_id: users(:unverified).id, user_email: users(:unverified).email, user_email_verified: false
    }, expires_in: 5.minutes)

    post "/api/v1/auth/sso_exchange", params: { code: code }

    assert_response :success
    assert_equal false, JSON.parse(response.body).dig("user", "email_verified")
  end

  private

    def verification_key(user, scope: "read_write")
      ApiKey.create!(user: user, name: "Verification key", key: ApiKey.generate_secure_key, scopes: [ scope ], source: "web")
    end

    def cache_linking_code(provider:, email:, uid: "google-uid-#{SecureRandom.hex(4)}")
      code = SecureRandom.urlsafe_base64(32)
      Rails.cache.write("mobile_sso_link:#{code}", {
        provider: provider,
        uid: uid,
        email: email,
        first_name: "Link",
        last_name: "Test",
        name: "Link Test",
        device_info: @device_info.stringify_keys,
        allow_account_creation: false
      }, expires_in: 10.minutes)
      code
    end
end
