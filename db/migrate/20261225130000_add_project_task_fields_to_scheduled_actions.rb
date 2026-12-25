# frozen_string_literal: true

class AddProjectTaskFieldsToScheduledActions < ActiveRecord::Migration[7.1]
  def change
    add_column :scheduled_actions, :project_task_id, :string
    add_column :scheduled_actions, :project_task_column_id, :string
    add_column :scheduled_actions, :project_task_column_name, :string
    add_index :scheduled_actions, %i[project_task_id status]
  end
end
