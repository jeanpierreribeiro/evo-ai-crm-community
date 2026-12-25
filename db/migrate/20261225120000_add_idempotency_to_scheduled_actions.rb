# frozen_string_literal: true

class AddIdempotencyToScheduledActions < ActiveRecord::Migration[7.1]
  def change
    add_column :scheduled_actions, :idempotency_key, :string
    add_column :scheduled_actions, :idempotency_fingerprint, :string
    add_index :scheduled_actions, %i[created_by idempotency_key], unique: true,
              where: 'idempotency_key IS NOT NULL', name: 'index_scheduled_actions_on_creator_and_idempotency_key'
  end
end
