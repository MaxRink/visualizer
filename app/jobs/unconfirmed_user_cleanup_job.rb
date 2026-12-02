class UnconfirmedUserCleanupJob < ApplicationJob
  queue_as :low

  # Deleting accounts is a hosted-service housekeeping task. Self-hosted
  # operators manage their own users, so the job is a no-op there.
  def perform
    return if User.self_hosted?

    User.unconfirmed.where(created_at: ..User::Account::CONFIRMATION_WINDOW.ago).where.missing(:shots).destroy_all
  end
end
