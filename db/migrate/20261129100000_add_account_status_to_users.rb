class AddAccountStatusToUsers < ActiveRecord::Migration[8.1]
  def change
    create_enum :user_account_status, %w[unconfirmed active disabled]
    add_column :users, :account_status, :enum, enum_type: :user_account_status, default: "unconfirmed", null: false
    up_only do
      execute "UPDATE users SET account_status = 'active' WHERE confirmed_at IS NOT NULL"
      # Fork: upstream adds "AND confirmed_at IS NOT NULL" and maps the other
      # disabled rows to unconfirmed, assuming the cleanup job disabled them.
      # Here that job is a no-op (self-hosted) and the admin area disables
      # unconfirmed users too, so a confirmation link would re-enable them.
      # Fail closed: every disabled_at row stays disabled; an admin can enable it.
      execute "UPDATE users SET account_status = 'disabled' WHERE disabled_at IS NOT NULL"
    end
  end
end
