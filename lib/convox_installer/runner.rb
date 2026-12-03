# frozen_string_literal: true

module ConvoxInstaller
  # Runs named steps and reports them.
  #
  # Every step checks the current state before it changes anything, so an install can be
  # re-run after a failure and skips what is already done. In `plan` and `status` a step
  # runs its read-only checks and stops before the first change, reporting what install
  # would do.
  class Runner
    STEP_END = :convox_installer_step_end

    # Passed to each step's block.
    class StepHandle
      attr_reader :name

      def initialize(runner, name)
        @runner = runner
        @name = name
        @info = {}
      end

      # Nothing to do: the step is already in the state it would create.
      def skip!(reason = nil, **info)
        throw STEP_END, { status: 'skipped', state: 'present', reason: reason }.merge(info).compact
      end

      # Call this right before the first change. In plan and status it ends the step and
      # reports the change; in install it does nothing and the step goes on.
      def plan!(action:, state: 'missing', reason: nil, **info)
        @info.merge!(info.compact)
        return unless @runner.dry_run?

        throw STEP_END, { status: 'pending', state: state, action: action, reason: reason }.merge(@info).compact
      end

      # Extra fields for the step's final event.
      def info(**data)
        @info.merge!(data.compact)
      end

      def collected_info = @info
    end

    attr_reader :context, :steps, :outputs

    def initialize(context)
      @context = context
      @steps = []
      @outputs = {}
      @finished = false
    end

    def dry_run? = context.dry_run?
    def command = context.command

    # check: a lambda that returns true when the step is already done.
    # run_in_dry_run: false means the block makes changes without calling plan! first, so in
    # plan and status it doesn't run (the step is pending unless check says it's done).
    def step(name, description = nil, check: nil, run_in_dry_run: true)
      name = name.to_s
      handle = StepHandle.new(self, name)
      reporter.say("==> #{name}#{": #{description}" if description}") unless dry_run?
      reporter.event('step', step: name, status: 'started', description: description) unless dry_run?

      value = nil
      outcome = catch(STEP_END) do
        handle.skip!('already done') if check&.call
        handle.plan!(action: 'run') if check || !run_in_dry_run
        value = yield(handle) if block_given?
        nil
      end
      outcome ||= { status: 'done' }.merge(handle.collected_info)
      record(name, description, outcome)
      value
    rescue NotYetAvailable => e
      e.step ||= name
      record(name, description, { status: 'pending', state: 'unknown', reason: e.message })
      raise
    rescue Error => e
      e.step ||= name
      record(name, description, failure(e))
      raise
    rescue StandardError => e
      error = StepFailed.new(
        "Step #{name} failed: #{e.message}",
        step: name,
        next_step: 'Fix the problem above, then run the same command again. Finished steps are skipped.'
      )
      error.set_backtrace(e.backtrace)
      record(name, description, failure(error))
      raise error
    end

    def add_output(key, value)
      outputs[key.to_s] = value
    end

    # Emits the final result event and returns the exit code.
    def finish(exception = nil)
      return @exit_code if @finished

      @finished = true
      code, error = classify(exception)
      result = {
        command: command.to_s,
        status: result_status(code, exception),
        exit_code: code,
        steps: steps.map { |s| s.slice(:step, :status, :action, :state) },
        outputs: outputs.empty? ? nil : outputs,
        config_file: context.config_file,
        error: error
      }
      if dry_run?
        pending = steps.select { |s| s[:status] == 'pending' }.map { |s| s[:step] }
        result[:pending] = pending
        result[:changes_pending] = pending.any?
        if exception.is_a?(NotYetAvailable)
          result[:stopped_early] =
            { step: exception.step, reason: exception.message }.compact
        end
      end
      reporter.event('result', **result.compact)
      report_to_human(code, exception, error)
      @exit_code = code
    end

    private

    def reporter = context.reporter

    def record(name, description, outcome)
      entry = { step: name, description: description }.merge(outcome).compact
      steps << entry
      reporter.event('step', **entry)
      log_outcome(entry)
    end

    def log_outcome(entry)
      text = case entry[:status]
             when 'skipped' then "    already done#{" (#{entry[:reason]})" if entry[:reason]}"
             when 'pending' then "    would #{entry[:action] || 'run'}#{": #{entry[:reason]}" if entry[:reason]}"
             when 'failed' then "    failed: #{entry.dig(:error, :message)}"
             end
      if dry_run?
        reporter.say("#{entry[:step].ljust(28)} #{entry[:status]}#{" -#{text.sub(/\A\s+/, ' ')}" if text}")
      elsif text
        reporter.say(text)
      end
    end

    def failure(error)
      { status: 'failed', error: error_hash(error) }
    end

    def error_hash(error)
      {
        type: error.respond_to?(:type) ? error.type : 'error',
        message: error.message,
        step: error.respond_to?(:step) ? error.step : nil,
        next_step: error.respond_to?(:next_step) ? error.next_step : nil
      }.merge(error.respond_to?(:details) ? error.details : {}).compact
    end

    def classify(exception)
      case exception
      when nil then [ExitCodes::SUCCESS, nil]
      when SystemExit
        code = exception.status
        error = code.zero? ? nil : { type: 'exit', message: "The script exited with status #{code}." }
        [code, error]
      when NotYetAvailable
        return [ExitCodes::SUCCESS, nil] if dry_run?

        [ExitCodes::PRECONDITION_FAILED, error_hash(exception).merge(type: 'precondition_failed')]
      when Interrupt then [ExitCodes::INTERRUPTED, { type: 'interrupted', message: 'Interrupted.' }]
      when Error then [exception.exit_code, error_hash(exception)]
      else [ExitCodes::ERROR, error_hash(exception).merge(type: 'unexpected_error')]
      end
    end

    def result_status(code, exception)
      return 'succeeded' if code.zero?
      return 'cancelled' if exception.is_a?(Cancelled) || exception.is_a?(Interrupt)

      'failed'
    end

    def report_to_human(code, exception, error)
      if code.zero?
        if dry_run?
          pending = steps.count { |s| s[:status] == 'pending' }
          reporter.say
          reporter.say(if pending.zero?
                         'Nothing to change.'
                       else
                         "#{pending} step(s) would make changes. Run install to apply them."
                       end)
          reporter.say("Stopped early: #{exception.message}") if exception.is_a?(NotYetAvailable)
        end
        return
      end
      return if error.nil? || exception.is_a?(SystemExit)

      reporter.say
      reporter.logger.error(error[:message])
      reporter.say("Next: #{error[:next_step]}") if error[:next_step]
    end
  end
end
