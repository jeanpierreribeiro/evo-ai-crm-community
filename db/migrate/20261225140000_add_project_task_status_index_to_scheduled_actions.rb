# frozen_string_literal: true

class AddProjectTaskStatusIndexToScheduledActions < ActiveRecord::Migration[7.1]
  disable_ddl_transaction!

  def change
    add_index :scheduled_actions, %i[project_task_id status],
              algorithm: :concurrently, if_not_exists: true
  end
end
