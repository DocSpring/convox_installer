# frozen_string_literal: true

module ConvoxInstaller
  # Process exit codes. Agents and CI can branch on these.
  module ExitCodes
    SUCCESS = 0
    # An unexpected error (a bug in the gem or the install script).
    ERROR = 1
    # A setting is missing or invalid, or the command line could not be parsed.
    MISSING_INPUT = 2
    # Something outside the installer is not ready: a missing tool, an old version,
    # no AWS credentials, the wrong AWS account.
    PRECONDITION_FAILED = 3
    # A step started and failed (a convox or terraform command returned an error).
    STEP_FAILED = 4
    # The input ended at a prompt (Ctrl-D, or stdin closed) before the person answered.
    CANCELLED = 5
    # Interrupted with Ctrl-C (SIGINT).
    INTERRUPTED = 130
  end

  class Error < StandardError
    attr_reader :next_step
    attr_accessor :step

    def initialize(message = nil, next_step: nil, step: nil)
      super(message)
      @next_step = next_step
      @step = step
    end

    def exit_code = ExitCodes::ERROR
    def type = 'error'
    def details = {}
  end

  class MissingInput < Error
    attr_reader :missing, :invalid

    def initialize(message = nil, missing: [], invalid: {}, next_step: nil, step: nil)
      super(message, next_step: next_step, step: step)
      @missing = missing.map(&:to_s)
      @invalid = invalid.transform_keys(&:to_s)
    end

    def exit_code = ExitCodes::MISSING_INPUT
    def type = 'missing_input'

    def details
      result = {}
      result[:missing] = missing if missing.any?
      result[:invalid] = invalid if invalid.any?
      result
    end
  end

  class UsageError < MissingInput
    def type = 'usage'
  end

  class PreconditionFailed < Error
    def exit_code = ExitCodes::PRECONDITION_FAILED
    def type = 'precondition_failed'
  end

  class StepFailed < Error
    def exit_code = ExitCodes::STEP_FAILED
    def type = 'step_failed'
  end

  class Cancelled < Error
    def exit_code = ExitCodes::CANCELLED
    def type = 'cancelled'
  end

  # Raised in `plan` and `status` when a later step needs something that doesn't exist yet
  # (for example the database URL before the database is created). The run stops there and
  # exits 0: everything after it is pending.
  class NotYetAvailable < Error
    def exit_code = ExitCodes::SUCCESS
    def type = 'not_yet_available'
  end
end
