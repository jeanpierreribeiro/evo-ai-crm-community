# frozen_string_literal: true

class AddProcessRunFieldsToScheduledActions < ActiveRecord::Migration[7.1]
  def change
    add_column :scheduled_actions, :process_run_id, :string
    add_column :scheduled_actions, :process_run_step_id, :string
    add_column :scheduled_actions, :execution_attempt, :integer, null: false, default: 0
    add_index :scheduled_actions, %i[process_run_id status]
  end
end
