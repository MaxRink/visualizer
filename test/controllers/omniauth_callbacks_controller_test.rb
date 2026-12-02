require "test_helper"

class OmniauthCallbacksControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @issuer = "https://auth.example.test"
    @previous_issuer = ENV["OIDC_ISSUER"]
    @previous_admin_group = ENV["OIDC_ADMIN_GROUP"]
    ENV["OIDC_ISSUER"] = @issuer
    ENV.delete("OIDC_ADMIN_GROUP")
    host! "example.com"
    OmniAuth.config.test_mode = true
    OmniAuth.config.mock_auth[:airtable] = OmniAuth::AuthHash.new(
      provider: "airtable",
      uid: "airtable-uid",
      credentials: {token: "token", refresh_token: "refresh", expires_at: 1.hour.from_now.to_i}
    )
  end

  teardown do
    ENV["OIDC_ISSUER"] = @previous_issuer
    ENV["OIDC_ADMIN_GROUP"] = @previous_admin_group
    OmniAuth.config.test_mode = false
    OmniAuth.config.mock_auth[:airtable] = nil
  end

  test "requires POST for the OIDC login request" do
    assert_equal [:post], OmniAuth.config.allowed_request_methods
  end

  test "GET is rejected and the sign-in form starts the OIDC flow with POST" do
    previous_oidc_values = %w[OIDC_ISSUER OIDC_CLIENT_ID OIDC_CLIENT_SECRET].index_with { |key| ENV[key] }
    ENV["OIDC_ISSUER"] = "https://auth.example.test"
    ENV["OIDC_CLIENT_ID"] = "visualizer-test-client"
    ENV["OIDC_CLIENT_SECRET"] = "visualizer-test-secret"

    get "/auth/homelab_oidc"

    assert_response :method_not_allowed
    assert_equal "POST", response.headers["Allow"]

    get new_session_url

    assert_response :success
    assert_select "form[action=?][method=post]", sign_in_with_homelab_oidc_path
    assert_equal "POST", Rails.application.routes.routes.find { |route| route.name == "sign_in_with_homelab_oidc" }.verb
  ensure
    previous_oidc_values&.each { |key, value| ENV[key] = value }
  end

  test "signs in an identity matched by issuer and subject" do
    user = create(:user)
    create(:identity, user:, provider: "homelab_oidc", uid: "subject-1")

    get homelab_oidc_callback_url, env: oidc_env("subject-1")

    assert_redirected_to shots_url
    assert_equal user.id, Session.order(:created_at).last.user_id
  end

  test "creates a confirmed user for a new verified identity" do
    assert_difference ["User.count", "Identity.count", "Session.count"], 1 do
      get homelab_oidc_callback_url, env: oidc_env("new-subject", "new@example.test", true)
    end

    user = User.find_by!(email: "new@example.test")
    assert user.active?
    assert_not_nil user.confirmed_at
    assert_redirected_to shots_url
    assert_equal user.id, Session.order(:created_at).last.user_id
  end

  test "maps only the configured OIDC admin group to admin and developer" do
    ENV["OIDC_ADMIN_GROUP"] = "homelab-admins"

    assert_difference ["User.count", "Identity.count", "Session.count"], 1 do
      get homelab_oidc_callback_url, env: oidc_env("admin-subject", "admin@example.test", true, ["homelab-admins"])
    end

    user = User.find_by!(email: "admin@example.test")
    assert user.admin?
    assert user.developer?
  end

  test "does not grant admin when the trusted group is absent" do
    ENV["OIDC_ADMIN_GROUP"] = "homelab-admins"

    get homelab_oidc_callback_url, env: oidc_env("ordinary-subject", "ordinary@example.test", true, ["users"])

    user = User.find_by!(email: "ordinary@example.test")
    assert_not user.admin?
    assert_not user.developer?
  end

  test "restores the prior roles when the configured admin group is renamed" do
    ENV["OIDC_ADMIN_GROUP"] = "homelab-admins"
    user = create(:user)
    identity = create(:identity, user:, provider: "homelab_oidc", uid: "managed-subject",
      oidc_role_managed: true, oidc_role_group: "homelab-admins",
      oidc_previous_admin: false, oidc_previous_developer: true)
    user.update!(admin: true, developer: true)
    ENV["OIDC_ADMIN_GROUP"] = "new-admin-group"

    get homelab_oidc_callback_url, env: oidc_env("managed-subject", user.email, true, ["users"])

    assert_redirected_to shots_url
    assert_not user.reload.admin?
    assert user.developer?
    assert_not identity.reload.oidc_role_managed?
  end

  test "restores the prior roles when the admin group is unset" do
    user = create(:user)
    identity = create(:identity, user:, provider: "homelab_oidc", uid: "managed-subject",
      oidc_role_managed: true, oidc_role_group: "homelab-admins",
      oidc_previous_admin: true, oidc_previous_developer: false)
    user.update!(admin: true, developer: true)
    ENV.delete("OIDC_ADMIN_GROUP")

    get homelab_oidc_callback_url, env: oidc_env("managed-subject", user.email, true, ["users"])

    assert_redirected_to shots_url
    assert user.reload.admin?
    assert_not user.developer?
    assert_not identity.reload.oidc_role_managed?
  end

  test "does not alter an unmanaged local administrator" do
    user = create(:user, :admin)
    create(:identity, user:, provider: "homelab_oidc", uid: "local-admin-subject",
      oidc_role_managed: false)
    ENV.delete("OIDC_ADMIN_GROUP")

    get homelab_oidc_callback_url, env: oidc_env("local-admin-subject", user.email, true, ["users"])

    assert_redirected_to shots_url
    assert user.reload.admin?
    assert user.developer? == false
  end

  test "does not create a user without a verified email claim" do
    assert_no_difference ["User.count", "Identity.count", "Session.count"] do
      get homelab_oidc_callback_url, env: oidc_env("new-subject", "new@example.test", false)
    end

    assert_redirected_to new_session_url
  end

  test "rejects a callback issued by a different provider" do
    assert_no_difference ["User.count", "Identity.count", "Session.count"] do
      get homelab_oidc_callback_url, env: oidc_env("wrong-issuer", "new@example.test", true, [], "https://evil.example.test")
    end

    assert_redirected_to new_session_url
  end

  test "linking an OIDC identity to the signed-in local admin preserves admin access" do
    admin = create(:user, :admin)
    sign_in(admin)

    assert_difference "Identity.count", 1 do
      get homelab_oidc_callback_url, env: oidc_env("admin-subject", admin.email, true)
    end

    assert_redirected_to shots_url
    assert admin.reload.admin?
    assert_equal admin, Identity.find_by!(provider: "homelab_oidc", uid: "admin-subject").user
  end

  test "does not link an unrecognised subject by matching email" do
    user = create(:user, email: "owner@example.test")

    assert_enqueued_jobs 1, only: ActionMailer::MailDeliveryJob do
      get homelab_oidc_callback_url, env: oidc_env("new-subject", "owner@example.test")
    end

    assert_redirected_to homelab_oidc_link_url
    assert_not user.identities.exists?(provider: "homelab_oidc", uid: "new-subject")
  end

  test "links an existing account after the emailed confirmation link is opened" do
    user = create(:user, email: "owner@example.test")

    perform_enqueued_jobs do
      get homelab_oidc_callback_url, env: oidc_env("new-subject", "owner@example.test")
    end

    mail = ActionMailer::Base.deliveries.last
    link = mail.text_part.decoded[%r{/auth/homelab_oidc/link/\S+}]
    assert link.present?, "expected the confirmation link in the email"

    assert_difference ["Identity.count", "Session.count"], 1 do
      get link
    end

    assert_redirected_to shots_url
    identity = Identity.find_by!(provider: "homelab_oidc", uid: "new-subject")
    assert_equal user, identity.user
    assert_equal "owner@example.test", identity.email
  end

  test "rejects the confirmation link once it expires" do
    user = create(:user, email: "owner@example.test")

    perform_enqueued_jobs do
      get homelab_oidc_callback_url, env: oidc_env("expired-subject", "owner@example.test")
    end

    link = ActionMailer::Base.deliveries.last.text_part.decoded[%r{/auth/homelab_oidc/link/\S+}]

    travel 16.minutes do
      assert_no_difference "Identity.count" do
        get link
      end
    end

    assert_redirected_to new_session_url
    assert_not user.identities.exists?(provider: "homelab_oidc", uid: "expired-subject")
  end

  test "links a signed-in OIDC-only account without email confirmation" do
    user = create(:user, oidc_provisioned: true)
    sign_in(user)

    assert_difference "Identity.count", 1 do
      get homelab_oidc_callback_url, env: oidc_env("profile-subject", user.email, true)
    end

    assert_redirected_to shots_url
    assert_equal user, Identity.find_by!(provider: "homelab_oidc", uid: "profile-subject").user
  end

  test "OIDC_ALLOWED_GROUP refuses new accounts outside the group" do
    previous = ENV["OIDC_ALLOWED_GROUP"]
    ENV["OIDC_ALLOWED_GROUP"] = "homelab-users"
    begin
      assert_no_difference ["User.count", "Identity.count"] do
        get homelab_oidc_callback_url, env: oidc_env("outsider", "outsider@example.test", true, ["other-group"])
      end
    ensure
      ENV["OIDC_ALLOWED_GROUP"] = previous
    end

    assert_response :forbidden
    assert_includes response.body, "Not invited"
  end

  test "OIDC_ALLOWED_GROUP admits new accounts from the group" do
    previous = ENV["OIDC_ALLOWED_GROUP"]
    ENV["OIDC_ALLOWED_GROUP"] = "homelab-users"
    begin
      assert_difference "User.count", 1 do
        get homelab_oidc_callback_url, env: oidc_env("invited", "invited@example.test", true, ["homelab-users"])
      end
    ensure
      ENV["OIDC_ALLOWED_GROUP"] = previous
    end

    assert_redirected_to shots_url
  end

  test "airtable callback connects premium users" do
    user = create(:user, :premium)
    sign_in(user)
    stub_request(:get, "https://api.airtable.com/v0/meta/bases")
      .to_return(status: 200, body: {bases: [{id: "appCreate", name: "Visualizer", permissionLevel: "create"}]}.to_json)
    stub_request(:get, "https://api.airtable.com/v0/bases/appCreate/webhooks")
      .to_return(status: 200, body: {webhooks: []}.to_json)
    stub_request(:post, "https://api.airtable.com/v0/bases/appCreate/webhooks")
      .to_return(status: 200, body: {id: "achNew"}.to_json)

    assert_enqueued_with(job: AirtableUploadAllJob, args: [user]) do
      get "/auth/airtable/callback"
    end

    assert_redirected_to shots_path
    assert_equal 1, user.identities.by_provider(:airtable).count
    assert_equal "appCreate", user.identities.by_provider(:airtable).first.airtable_info.base_id
  end

  test "airtable callback disconnects when no base can be created in" do
    user = create(:user, :premium)
    sign_in(user)
    stub_request(:get, "https://api.airtable.com/v0/meta/bases")
      .to_return(status: 200, body: {bases: [{id: "appEdit", name: "Visualizer", permissionLevel: "edit"}]}.to_json)

    assert_no_enqueued_jobs only: AirtableUploadAllJob do
      get "/auth/airtable/callback"
    end

    assert_redirected_to shots_path
    assert_match "Creator", flash[:alert]
    assert_empty user.identities.by_provider(:airtable)
  end

  test "airtable callback ignores non-premium users" do
    user = create(:user)
    sign_in(user)

    assert_no_enqueued_jobs do
      get "/auth/airtable/callback"
    end

    assert_redirected_to premium_index_path
    assert_empty user.identities
  end

  test "airtable callback requires authentication" do
    assert_no_difference "Identity.count" do
      get "/auth/airtable/callback"
    end

    assert_redirected_to new_session_url
  end

  private

  def oidc_env(subject, email = "user@example.test", email_verified = true, groups = nil, issuer = @issuer)
    raw_info = {"iss" => issuer}
    raw_info["groups"] = groups if groups
    {"omniauth.auth" => {
      "provider" => "homelab_oidc",
      "uid" => subject,
      "info" => {"email" => email, "email_verified" => email_verified},
      "extra" => {"raw_info" => raw_info}
    }}
  end
end
