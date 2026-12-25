# frozen_string_literal: true

class ScheduledActionsProcessorJob < ApplicationJob
  # Temporarily using scheduled_jobs queue until scheduler pod is updated with scheduled_actions queue
  queue_as :scheduled_jobs

  # Process all due scheduled actions
  def perform(scheduled_action_id = nil, execution_attempt_expected = nil)
    if scheduled_action_id
      # Process specific action (used for retries)
      process_single_action(scheduled_action_id, execution_attempt_expected)
    else
      # Process all due actions
      recover_stuck_actions
      process_due_actions
    end
  end

  private

  def process_single_action(scheduled_action_id, execution_attempt_expected = nil)
    scheduled_action = ScheduledAction.find_by(id: scheduled_action_id)
    return unless scheduled_action

    Rails.logger.info "Processing scheduled action: #{scheduled_action.id}"
    ScheduledActions::ExecutorService.new(scheduled_action).execute(execution_attempt_expected: execution_attempt_expected)
  end

  def recover_stuck_actions
    ScheduledAction.where(status: 'executing').where('updated_at < ?', 15.minutes.ago)
                   .update_all(status: 'failed', retry_count: Arel.sql('max_retries'),
                               error_message: 'Execução interrompida; a ação pode ter sido enviada. Confira antes de tentar de novo.', updated_at: Time.current)
  end

  def process_due_actions
    # Find all scheduled actions that are due
    due_actions = ScheduledAction.due.limit(100)

    Rails.logger.info "Found #{due_actions.count} due scheduled actions"

    due_actions.find_each do |scheduled_action|
      begin
        Rails.logger.info "Processor: About to execute scheduled action #{scheduled_action.id}"
        result = ScheduledActions::ExecutorService.new(scheduled_action).execute
        Rails.logger.info "Processor: Execute returned #{result} for action #{scheduled_action.id}"
      rescue StandardError => e
        Rails.logger.error "Error processing scheduled action #{scheduled_action.id}: #{e.message}"
        Rails.logger.error e.backtrace.join("\n")
      end
    end
  end
end

