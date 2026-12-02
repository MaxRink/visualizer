require "resolv"

class User < ApplicationRecord
  include Sluggable
  include VariableImageAttachment
  slug_from :name

  has_secure_password

  EMAIL_NOTIFICATIONS = %w[yearly_brew newsletter shot_uploaded].freeze
  OPT_IN_EMAIL_NOTIFICATIONS = %w[shot_uploaded].freeze
  DATE_FORMATS = {
    "dd.mm.yyyy" => "%d.%m.%Y",
    "mm.dd.yyyy" => "%m.%d.%Y",
    "yyyy.mm.dd" => "%Y.%m.%d"
  }.freeze

  has_many :sessions, dependent: :destroy
  has_many :shots, dependent: :nullify
  has_many :shared_shots, dependent: :nullify
  has_many :identities, dependent: :destroy
  has_many :oauth_applications, class_name: "Doorkeeper::Application", foreign_key: :owner_id, inverse_of: :owner, dependent: :destroy
  has_many :access_grants, class_name: "Doorkeeper::AccessGrant", foreign_key: :resource_owner_id, dependent: :destroy # rubocop:disable Rails/InverseOf
  has_many :access_tokens, class_name: "Doorkeeper::AccessToken", foreign_key: :resource_owner_id, dependent: :destroy # rubocop:disable Rails/InverseOf
  has_many :roasters, dependent: :destroy
  has_many :coffee_bags, through: :roasters
  has_many :tags, dependent: :destroy
  has_many :push_subscriptions, dependent: :destroy
  has_many :webauthn_credentials, dependent: :destroy
  has_many :dropdown_values, dependent: :destroy
  has_many :api_tokens, dependent: :destroy

  encrypts :upstream_api_token

  has_one_attached :avatar do |attachable|
    attachable.variant :thumb, resize_to_limit: [96, 96], format: :jpeg, saver: {strip: true}
  end

  enum :account_status, %w[unconfirmed active disabled].index_with(&:itself), validate: true

  enum :subscription_status, %w[trialing active canceling past_due paused ended].index_with(&:itself), prefix: :subscription, validate: {allow_nil: true}
  enum :coffee_management, %w[off on suspended].index_with(&:itself), prefix: true, validate: true

  validates :account_status, transition: {allowed: User::Account::TRANSITIONS}
  validates :coffee_management, transition: {allowed: User::Subscription::COFFEE_MANAGEMENT_TRANSITIONS}
  validates :email, presence: true, uniqueness: true, format: {with: /\A.*@.*\z/, message: "must be valid"}
  validate :email_domain_must_receive_mail, on: :create, if: -> { Rails.env.production? }
  validates :password, length: {minimum: 8}, if: :password_digest_changed?
  validates :name, presence: true, if: :public?
  validates :lemon_squeezy_customer_id, uniqueness: true, allow_blank: true
  validates :creem_customer_id, uniqueness: true, allow_blank: true
  validates_variable_image :avatar

  before_validation :set_webauthn_id
  before_validation :set_default_unsubscribed_from, on: :create
  before_validation :make_private, if: :disabled?
  after_update_commit :reflect_public_to_shots, if: -> { saved_change_to_public? }
  after_update_commit :update_coffee_management, if: :saved_change_to_coffee_management?
  after_update_commit :resume_premium_features, if: :premium_regained?
  after_update_commit :update_date_format_on_shots, if: -> { coffee_management_enabled? && saved_change_to_date_format? }

  generates_token_for :unsubscribe
  generates_token_for :email_confirmation, expires_in: User::Account::CONFIRMATION_WINDOW

  delegate :confirm, :disable, :enable, to: :account
  delegate :can_manage_premium?, to: :subscription

  scope :visible, -> { where(public: true) }
  scope :visible_or_id, ->(id) { id ? where(public: true).or(where(id:)) : where(public: true) }
  scope :order_by_name, -> { order("LOWER(name)") }

  normalizes :email, with: ->(e) { e.strip.downcase }

  def self.admin
    where(admin: true).first
  end

  def self.unsubscribe_by_token!(token)
    token_definition = token_definitions[:unsubscribe]
    payload = token_definition.message_verifier.verified(token, purpose: token_definition.full_purpose)
    return unless payload && payload["id"].present? && payload["notification"].present?

    user = find_by(id: payload["id"])
    return unless user

    unsubscribed_from = (user.unsubscribed_from + [payload["notification"]]).uniq
    user.update!(unsubscribed_from:)
    payload["notification"]
  end

  def self.email_domain_receives_mail?(email)
    domain = email.to_s[/@([^@]+)\z/, 1]
    return true unless domain&.ascii_only?

    config = Resolv::DNS::Config.default_config_hash.merge(raise_timeout_errors: true)
    mx_records = Resolv::DNS.open(config) do |dns|
      dns.timeouts = 3
      dns.getresources("#{domain.chomp(".")}.", Resolv::DNS::Resource::IN::MX)
    end
    mx_records.any? { it.exchange.to_s.present? }
  rescue Resolv::ResolvError
    true
  end

  def display_name
    name.presence || email
  end

  def gravatar_url
    hash = Digest::MD5.hexdigest(email.to_s.downcase)
    "https://www.gravatar.com/avatar/#{hash}.jpg"
  end

  def chart_settings
    super if premium?
  end

  def account
    User::Account.new(self)
  end

  def subscription
    User::Subscription.new(self)
  end

  # Self-hosted installs have no billing provider, so every user gets the
  # premium features. Billing state itself stays in User::Subscription.
  def premium?
    self_hosted? || subscription.premium?
  end

  # OIDC-provisioned accounts carry a random password nobody knows; treat it as
  # no password at all. PasswordsController clears the flag on reset.
  def usable_password?
    password_digest.present? && !oidc_provisioned?
  end

  def oidc_identity
    identities.by_provider("homelab_oidc").order(:created_at).first
  end

  def would_lock_out?(identity)
    !usable_password? && webauthn_credentials.none? && identities.where.not(id: identity.id).none?
  end

  class LastAdminError < StandardError; end

  # Admin changes lock the admin rows inside one transaction, so the check and
  # the write cannot interleave with another demotion, disable or delete.
  def demote_admin!
    self.class.transaction do
      admins = admin_ids_locked
      if admins.include?(id) && admins.size > 1
        update!(admin: false)
        true
      else
        false
      end
    end
  end

  def disable!
    self.class.transaction do
      admins = admin_ids_locked
      if admins.include?(id) && admins.size == 1
        false
      else
        disable
        true
      end
    end
  end

  def destroy_unless_last_admin!
    self.class.transaction do
      raise LastAdminError if admin_ids_locked == [id]

      destroy!
    end
  end

  def has_airtable?
    premium? && identities.by_provider(:airtable).exists?
  end

  def alert_airtable_base_full
    UserMailer.with(user: self).airtable_base_full.deliver_later if Rails.cache.write("airtable_base_full_alert/#{id}", true, expires_in: 1.day, unless_exist: true)
  end

  def coffee_management_enabled?
    premium? && (self_hosted? || coffee_management_on?)
  end

  def journal_enabled?
    premium? && (self_hosted? || journal_enabled)
  end

  # Grind suggestions are an admin preview upstream. A self-hosted instance with
  # an inference endpoint offers them to every user, like the premium features.
  def grind_suggestions?
    admin? || (self_hosted? && SystemOne.configured?)
  end

  def upstream_configured?
    upstream_push_enabled? && upstream_api_token.present?
  end

  def upload_keys
    api_tokens.active.order(:created_at)
  end

  # Kept for the "one key per user" callers and specs: revoke everything, then
  # issue a fresh key. The profile page manages individual keys instead.
  def rotate_upload_key!
    transaction do
      api_tokens.active.find_each(&:revoke!)
      api_tokens.create!
    end
  end

  def self_hosted?
    ENV["VISUALIZER_SELF_HOSTED"] == "true"
  end

  def self.self_hosted?
    ENV["VISUALIZER_SELF_HOSTED"] == "true"
  end

  def self.airtable_configured?
    AirtableConfig.configured?
  end

  def self.web_push_configured?
    WebPushConfig.configured?
  end

  def wants_fahrenheit?
    temperature_unit == "Fahrenheit"
  end

  def shot_metadata_fields
    super.presence || []
  end

  def coffee_bag_metadata_fields
    super.presence || []
  end

  def unsubscribed_from
    super.presence || []
  end

  def communication
    super.presence || []
  end

  def notify?(notification)
    unsubscribed_from.exclude?(notification.to_s)
  end

  def unsubscribe_token_for(notification)
    token_definition = self.class.token_definitions[:unsubscribe]
    token_definition.message_verifier.generate({id:, notification:}, purpose: token_definition.full_purpose)
  end

  def date_format
    super.presence || "dd.mm.yyyy"
  end

  def date_format_string
    DATE_FORMATS[date_format]
  end

  private

  # FOR UPDATE serialises concurrent admin changes; call this inside the
  # transaction that performs the write.
  def admin_ids_locked
    self.class.where(admin: true).lock.pluck(:id)
  end

  def email_domain_must_receive_mail
    errors.add(:email, "domain doesn't accept mail. Check for a typo.") unless self.class.email_domain_receives_mail?(email)
  end

  def set_webauthn_id
    self.webauthn_id ||= WebAuthn.generate_user_id
  end

  def set_default_unsubscribed_from
    self.unsubscribed_from = OPT_IN_EMAIL_NOTIFICATIONS if self[:unsubscribed_from].nil?
  end

  def make_private
    self.public = false
  end

  def generate_slug
    super if public?
  end

  def reflect_public_to_shots
    shots.update_all(public:) # rubocop:disable Rails/SkipsModelValidations
  end

  def update_coffee_management
    CoffeeManagementUpdateJob.perform_later(self)
  end

  # subscription.premium?, not premium?: the self-hosted override would make
  # every save look like regained premium and re-run the relink job.
  def premium_regained?
    subscription.premium? && !(premium_expires_at_before_last_save&.future? || supporter_before_last_save)
  end

  def resume_premium_features
    if coffee_management_suspended?
      subscription.resume
    elsif coffee_management_on? && !saved_change_to_coffee_management?
      update_coffee_management
    end
  end

  def update_date_format_on_shots
    CoffeeBag.refresh_shot_values_later_bulk(coffee_bags.select(:id))
  end
end

# == Schema Information
#
# Table name: users
# Database name: primary
#
#  id                         :uuid             not null, primary key
#  account_status             :enum             default("unconfirmed"), not null
#  admin                      :boolean          default(FALSE), not null
#  beta                       :boolean          default(FALSE), not null
#  chart_settings             :jsonb
#  coffee_bag_metadata_fields :jsonb
#  coffee_management          :enum             default("off"), not null
#  communication              :jsonb
#  confirmed_at               :datetime
#  date_format                :string
#  developer                  :boolean          default(FALSE), not null
#  email                      :string           default(""), not null
#  github                     :string
#  hide_shot_times            :boolean          default(FALSE), not null
#  journal_columns            :jsonb
#  journal_enabled            :boolean          default(FALSE), not null
#  last_read_change           :datetime
#  name                       :string
#  oidc_provisioned           :boolean          default(FALSE), not null
#  password_digest            :string           default(""), not null
#  premium_expires_at         :datetime
#  public                     :boolean          default(FALSE), not null
#  shot_metadata_fields       :jsonb
#  skin                       :string
#  slug                       :string
#  subscription_status        :enum
#  supporter                  :boolean          default(FALSE), not null
#  temperature_unit           :string
#  timezone                   :string
#  unified_chart              :boolean          default(FALSE), not null
#  unsubscribed_from          :jsonb
#  created_at                 :datetime         not null
#  updated_at                 :datetime         not null
#  creem_customer_id          :string
#  lemon_squeezy_customer_id  :string
#  stripe_customer_id         :string
#  webauthn_id                :string
#
# Indexes
#
#  index_users_on_creem_customer_id          (creem_customer_id) UNIQUE
#  index_users_on_email                      (email) UNIQUE
#  index_users_on_lemon_squeezy_customer_id  (lemon_squeezy_customer_id) UNIQUE
#  index_users_on_slug                       (slug) UNIQUE
#
